package proxy

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/window-of-ynau/yunong/server/internal/ssrf"
)

const (
	SearchProviderTavily = "tavily"
	SearchProviderBrave  = "brave"
	SearchProviderSerper = "serper"
	SearchProviderMock   = "mock"

	defaultSearchTimeout   = 15 * time.Second
	defaultSearchResults   = 5
	minSearchResults       = 1
	maxSearchResults       = 20
	maxSearchQueryRunes    = 512
	maxSearchResponseBytes = 2 << 20 // 2 MiB

	defaultTavilyBaseURL = "https://api.tavily.com"
	defaultBraveBaseURL  = "https://api.search.brave.com"
	defaultSerperBaseURL = "https://google.serper.dev"

	PublicMsgSearchError   = "搜索服务暂时不可用，请稍后重试"
	PublicMsgSearchTimeout = "搜索请求超时，请稍后重试"
)

// SearchRequest is the input payload for `/api/v1/search`.
type SearchRequest struct {
	Query      string `json:"query"`
	MaxResults int    `json:"max_results,omitempty"`
}

// SearchHit is a single normalized search result returned to clients.
type SearchHit struct {
	Title         string `json:"title"`
	URL           string `json:"url"`
	Snippet       string `json:"snippet"`
	PublishedDate string `json:"published_date,omitempty"`
}

// SearchResponse is the normalized output payload for `/api/v1/search`.
type SearchResponse struct {
	Provider string      `json:"provider"`
	Results  []SearchHit `json:"results"`
}

// SearchProxyConfig configures the server-side hosted SearchProxy.
type SearchProxyConfig struct {
	Pool         UpstreamPool // preferred; if nil, falls back to a static single-target pool built from Provider/APIKey/BaseURL
	Provider     string       // "tavily", "brave", "serper", or "mock"
	APIKey       string       // server-side secret; NEVER leaves the server or appears in errors/logs
	BaseURL      string       // optional override (required for "mock")
	UserAgent    string       // optional User-Agent applied if not already set on request
	MaxAttempts  int          // pre-header failover attempts, clamped to [1, 4] (default 1)
	Timeout      time.Duration
	AllowPrivate bool         // ONLY for local E2E / unit tests; false in production
	HTTPClient   *http.Client // optional custom client
	AuditSink    AuditSink
}

// SearchProxy executes hosted search requests without exposing upstream API keys.
type SearchProxy struct {
	cfg    SearchProxyConfig
	pool   UpstreamPool
	client *http.Client
}

// NewSearchProxy constructs a SearchProxy backed by ssrf.NewSafeHTTPClient.
func NewSearchProxy(cfg SearchProxyConfig) *SearchProxy {
	cfg.Provider = strings.ToLower(strings.TrimSpace(cfg.Provider))
	if cfg.Timeout <= 0 {
		cfg.Timeout = defaultSearchTimeout
	}
	cfg.MaxAttempts = clampMaxAttempts(cfg.MaxAttempts)

	pool := cfg.Pool
	if pool == nil && (cfg.Provider != "" || strings.TrimSpace(cfg.BaseURL) != "") {
		pool = StaticUpstreamPool{
			Targets: map[UpstreamKind]UpstreamTarget{
				UpstreamSearch: {
					URL:      cfg.BaseURL,
					APIKey:   cfg.APIKey,
					Provider: cfg.Provider,
				},
			},
		}
	}

	client := cfg.HTTPClient
	if client == nil {
		client = ssrf.NewSafeHTTPClient(ssrf.Options{
			AllowPrivate:  cfg.AllowPrivate,
			DialTimeout:   minDuration(cfg.Timeout, 10*time.Second),
			ClientTimeout: cfg.Timeout,
		})
	}
	return &SearchProxy{
		cfg:    cfg,
		pool:   pool,
		client: client,
	}
}

// Search validates the request, calls the configured upstream search provider,
// and returns normalized SearchResults. Upstream errors and secrets are always sanitized.
func (p *SearchProxy) Search(ctx context.Context, userID, requestID string, req SearchRequest) (*SearchResponse, *ProxyError) {
	query := strings.TrimSpace(req.Query)
	if query == "" {
		return nil, &ProxyError{Status: http.StatusBadRequest, Code: ErrCodeValidation, Message: "搜索关键词不能为空"}
	}
	if utf8.RuneCountInString(query) > maxSearchQueryRunes {
		return nil, &ProxyError{Status: http.StatusBadRequest, Code: ErrCodeValidation, Message: "搜索关键词过长（最多 512 字符）"}
	}
	if p.pool == nil {
		p.recordAudit(ctx, userID, requestID, "error", "search_upstream_unconfigured")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgSearchError}
	}

	maxRes := clampSearchMaxResults(req.MaxResults)
	maxAttempts := clampMaxAttempts(p.cfg.MaxAttempts)
	var lastErr *ProxyError
	for attempt := 1; attempt <= maxAttempts; attempt++ {
		if ctx.Err() != nil {
			if lastErr != nil {
				return nil, lastErr
			}
			p.recordAudit(ctx, userID, requestID, "error", "client_canceled")
			return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgSearchError}
		}
		res, perr, retryable := p.searchOnce(ctx, userID, requestID, query, maxRes, attempt)
		if perr == nil {
			return res, nil
		}
		lastErr = perr
		if !retryable || attempt >= maxAttempts || ctx.Err() != nil {
			return nil, lastErr
		}
	}
	return nil, lastErr
}

func (p *SearchProxy) searchOnce(ctx context.Context, userID, requestID, query string, maxRes, attempt int) (*SearchResponse, *ProxyError, bool) {
	lease, err := p.pool.Acquire(ctx, UpstreamRequest{
		Kind:      UpstreamSearch,
		Protocol:  p.cfg.Provider,
		Attempt:   attempt,
		RequestID: requestID,
	})
	if err != nil {
		p.recordAudit(ctx, userID, requestID, "error", "search_upstream_resolve_failed")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgSearchError}, false
	}

	start := time.Now()
	var reportOnce sync.Once
	report := func(outcome UpstreamOutcome) {
		reportOnce.Do(func() {
			outcome.Latency = time.Since(start)
			lease.ReportOutcome(outcome)
		})
	}

	target := lease.Target
	provider := strings.ToLower(strings.TrimSpace(target.Provider))
	if provider == "" {
		provider = p.cfg.Provider
	}

	httpReq, err := p.buildRequest(ctx, provider, target, query, maxRes)
	if err != nil {
		report(UpstreamOutcome{Success: false, Retryable: false, ErrReason: "search_build_request_failed"})
		p.recordAudit(ctx, userID, requestID, "error", "search_build_request_failed")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgSearchError}, false
	}
	applyUserAgentHeader(httpReq, p.cfg.UserAgent)

	resp, err := p.client.Do(httpReq)
	if err != nil {
		if isTimeoutErr(err) {
			report(UpstreamOutcome{
				Success:    false,
				StatusCode: http.StatusGatewayTimeout,
				Retryable:  true,
				ErrReason:  "search_upstream_timeout",
			})
			p.recordAudit(ctx, userID, requestID, "error", "search_upstream_timeout")
			return nil, &ProxyError{Status: http.StatusGatewayTimeout, Code: ErrCodeUpstreamTimeout, Message: PublicMsgSearchTimeout}, true
		}
		if ctx.Err() != nil {
			report(UpstreamOutcome{Success: false, StatusCode: 499, Retryable: false, ErrReason: "client_canceled"})
			p.recordAudit(ctx, userID, requestID, "error", "client_canceled")
			return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgSearchError}, false
		}
		report(UpstreamOutcome{Success: false, Retryable: true, ErrReason: "search_upstream_connect_error"})
		p.recordAudit(ctx, userID, requestID, "error", "search_upstream_connect_error")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgSearchError}, true
	}
	defer resp.Body.Close()

	servedProvider, servedModel := extractMagpieAttribution(resp)
	reportWithAttribution := func(outcome UpstreamOutcome) {
		if outcome.ServedProvider == "" {
			outcome.ServedProvider = servedProvider
		}
		if outcome.ServedModel == "" {
			outcome.ServedModel = servedModel
		}
		report(outcome)
	}

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		reason := fmt.Sprintf("search_upstream_http_%d", resp.StatusCode)
		retryable := isRetryableStatus(resp.StatusCode)
		reportWithAttribution(UpstreamOutcome{
			Success:    false,
			StatusCode: resp.StatusCode,
			Retryable:  retryable,
			ErrReason:  reason,
		})
		p.recordAudit(ctx, userID, requestID, "error", reason)
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgSearchError}, retryable
	}

	rawBody, err := ssrf.ReadBodyLimited(resp.Body, maxSearchResponseBytes)
	if err != nil {
		reason := "search_upstream_read_error"
		if errors.Is(err, ssrf.ErrBodyTooLarge) {
			reason = "search_upstream_body_too_large"
		}
		reportWithAttribution(UpstreamOutcome{
			Success:    false,
			StatusCode: resp.StatusCode,
			Retryable:  false,
			ErrReason:  reason,
		})
		p.recordAudit(ctx, userID, requestID, "error", reason)
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgSearchError}, false
	}

	hits, err := p.parseResponse(provider, rawBody, maxRes)
	if err != nil {
		reportWithAttribution(UpstreamOutcome{
			Success:    false,
			StatusCode: resp.StatusCode,
			Retryable:  false,
			ErrReason:  "search_upstream_parse_error",
		})
		p.recordAudit(ctx, userID, requestID, "error", "search_upstream_parse_error")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgSearchError}, false
	}
	if hits == nil {
		hits = make([]SearchHit, 0)
	}

	reportWithAttribution(UpstreamOutcome{Success: true, StatusCode: resp.StatusCode})
	return &SearchResponse{
		Provider: provider,
		Results:  hits,
	}, nil, false
}

func (p *SearchProxy) buildRequest(ctx context.Context, provider string, target UpstreamTarget, query string, maxResults int) (*http.Request, error) {
	switch provider {
	case SearchProviderTavily:
		base := strings.TrimRight(strings.TrimSpace(target.URL), "/")
		if base == "" {
			base = defaultTavilyBaseURL
		}
		endpoint := base
		if !strings.HasSuffix(endpoint, "/search") {
			endpoint += "/search"
		}
		if _, err := ssrf.ValidateURL(endpoint, p.cfg.AllowPrivate); err != nil {
			return nil, err
		}
		body, err := json.Marshal(map[string]any{
			"api_key":     target.APIKey,
			"query":       query,
			"max_results": maxResults,
		})
		if err != nil {
			return nil, err
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
		if err != nil {
			return nil, err
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "application/json")
		if target.AuthHeader != "" && target.APIKey != "" {
			req.Header.Set(target.AuthHeader, target.APIKey)
		}
		applyExtraHeaders(req, target.ExtraHeaders)
		return req, nil

	case SearchProviderBrave:
		base := strings.TrimRight(strings.TrimSpace(target.URL), "/")
		if base == "" {
			base = defaultBraveBaseURL
		}
		endpoint := base
		if !strings.HasSuffix(endpoint, "/res/v1/web/search") {
			endpoint += "/res/v1/web/search"
		}
		u, err := ssrf.ValidateURL(endpoint, p.cfg.AllowPrivate)
		if err != nil {
			return nil, err
		}
		q := u.Query()
		q.Set("q", query)
		q.Set("count", strconv.Itoa(maxResults))
		u.RawQuery = q.Encode()
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
		if err != nil {
			return nil, err
		}
		req.Header.Set("Accept", "application/json")
		if target.APIKey != "" {
			if target.AuthHeader != "" {
				req.Header.Set(target.AuthHeader, target.APIKey)
			} else {
				req.Header.Set("X-Subscription-Token", target.APIKey)
			}
		}
		applyExtraHeaders(req, target.ExtraHeaders)
		return req, nil

	case SearchProviderSerper:
		base := strings.TrimRight(strings.TrimSpace(target.URL), "/")
		if base == "" {
			base = defaultSerperBaseURL
		}
		endpoint := base
		if !strings.HasSuffix(endpoint, "/search") {
			endpoint += "/search"
		}
		if _, err := ssrf.ValidateURL(endpoint, p.cfg.AllowPrivate); err != nil {
			return nil, err
		}
		body, err := json.Marshal(map[string]any{
			"q":   query,
			"num": maxResults,
		})
		if err != nil {
			return nil, err
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
		if err != nil {
			return nil, err
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "application/json")
		if target.APIKey != "" {
			if target.AuthHeader != "" {
				req.Header.Set(target.AuthHeader, target.APIKey)
			} else {
				req.Header.Set("X-API-KEY", target.APIKey)
			}
		}
		applyExtraHeaders(req, target.ExtraHeaders)
		return req, nil

	case SearchProviderMock:
		base := strings.TrimRight(strings.TrimSpace(target.URL), "/")
		if base == "" {
			return nil, errors.New("mock search provider requires BaseURL")
		}
		u, err := ssrf.ValidateURL(base, p.cfg.AllowPrivate)
		if err != nil {
			return nil, err
		}
		if u.Path == "" || u.Path == "/" {
			u.Path = "/search"
		}
		body, err := json.Marshal(map[string]any{
			"query":       query,
			"max_results": maxResults,
		})
		if err != nil {
			return nil, err
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, u.String(), bytes.NewReader(body))
		if err != nil {
			return nil, err
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "application/json")
		if target.APIKey != "" {
			if target.AuthHeader != "" {
				req.Header.Set(target.AuthHeader, target.APIKey)
			} else {
				req.Header.Set("Authorization", "Bearer "+target.APIKey)
			}
		}
		applyExtraHeaders(req, target.ExtraHeaders)
		return req, nil

	default:
		return nil, fmt.Errorf("unsupported search provider %q", provider)
	}
}

func (p *SearchProxy) parseResponse(provider string, raw []byte, maxResults int) ([]SearchHit, error) {
	switch provider {
	case SearchProviderTavily:
		var payload struct {
			Results []struct {
				Title         string `json:"title"`
				URL           string `json:"url"`
				Content       string `json:"content"`
				Snippet       string `json:"snippet"`
				PublishedDate string `json:"published_date"`
			} `json:"results"`
		}
		if err := json.Unmarshal(raw, &payload); err != nil {
			return nil, err
		}
		hits := make([]SearchHit, 0, min(len(payload.Results), maxResults))
		for _, r := range payload.Results {
			if len(hits) >= maxResults {
				break
			}
			if !isValidHitURL(r.URL) {
				continue
			}
			snippet := r.Content
			if snippet == "" {
				snippet = r.Snippet
			}
			title := r.Title
			if title == "" {
				title = r.URL
			}
			hits = append(hits, SearchHit{
				Title:         title,
				URL:           r.URL,
				Snippet:       snippet,
				PublishedDate: r.PublishedDate,
			})
		}
		return hits, nil

	case SearchProviderBrave:
		var payload struct {
			Web struct {
				Results []struct {
					Title       string `json:"title"`
					URL         string `json:"url"`
					Description string `json:"description"`
					Age         string `json:"age"`
				} `json:"results"`
			} `json:"web"`
		}
		if err := json.Unmarshal(raw, &payload); err != nil {
			return nil, err
		}
		hits := make([]SearchHit, 0, min(len(payload.Web.Results), maxResults))
		for _, r := range payload.Web.Results {
			if len(hits) >= maxResults {
				break
			}
			if !isValidHitURL(r.URL) {
				continue
			}
			title := r.Title
			if title == "" {
				title = r.URL
			}
			hits = append(hits, SearchHit{
				Title:         title,
				URL:           r.URL,
				Snippet:       r.Description,
				PublishedDate: r.Age,
			})
		}
		return hits, nil

	case SearchProviderSerper:
		var payload struct {
			Organic []struct {
				Title   string `json:"title"`
				Link    string `json:"link"`
				Snippet string `json:"snippet"`
				Date    string `json:"date"`
			} `json:"organic"`
		}
		if err := json.Unmarshal(raw, &payload); err != nil {
			return nil, err
		}
		hits := make([]SearchHit, 0, min(len(payload.Organic), maxResults))
		for _, r := range payload.Organic {
			if len(hits) >= maxResults {
				break
			}
			if !isValidHitURL(r.Link) {
				continue
			}
			title := r.Title
			if title == "" {
				title = r.Link
			}
			hits = append(hits, SearchHit{
				Title:         title,
				URL:           r.Link,
				Snippet:       r.Snippet,
				PublishedDate: r.Date,
			})
		}
		return hits, nil

	case SearchProviderMock:
		var payload struct {
			Results []SearchHit `json:"results"`
			Hits    []SearchHit `json:"hits"`
		}
		if err := json.Unmarshal(raw, &payload); err != nil {
			return nil, err
		}
		src := payload.Results
		if len(src) == 0 {
			src = payload.Hits
		}
		hits := make([]SearchHit, 0, min(len(src), maxResults))
		for _, r := range src {
			if len(hits) >= maxResults {
				break
			}
			if !isValidHitURL(r.URL) {
				continue
			}
			if r.Title == "" {
				r.Title = r.URL
			}
			hits = append(hits, r)
		}
		return hits, nil

	default:
		return nil, fmt.Errorf("unsupported search provider %q", provider)
	}
}

func (p *SearchProxy) recordAudit(ctx context.Context, userID, requestID, decision, reason string) {
	if p.cfg.AuditSink == nil {
		return
	}
	p.cfg.AuditSink.RecordAudit(context.WithoutCancel(ctx), AuditEvent{
		UserID:    userID,
		RequestID: requestID,
		Action:    "search",
		Decision:  decision,
		Reason:    reason,
	})
}

func clampSearchMaxResults(n int) int {
	if n <= 0 {
		return defaultSearchResults
	}
	if n < minSearchResults {
		return minSearchResults
	}
	if n > maxSearchResults {
		return maxSearchResults
	}
	return n
}

func isValidHitURL(raw string) bool {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u == nil {
		return false
	}
	scheme := strings.ToLower(u.Scheme)
	return (scheme == "http" || scheme == "https") && u.Host != ""
}
