package proxy

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/ssrf"
)

const (
	defaultRAGUpstreamTimeout = 20 * time.Second
	defaultEmbeddingMaxBytes  = 16 << 20 // 16 MiB
	defaultRerankMaxBytes     = 4 << 20  // 4 MiB

	PublicMsgEmbeddingError   = "向量服务暂时不可用，请稍后重试"
	PublicMsgEmbeddingTimeout = "向量请求超时，请稍后重试"
	PublicMsgRerankError      = "重排服务暂时不可用，请稍后重试"
	PublicMsgRerankTimeout    = "重排请求超时，请稍后重试"
)

// EmbedRequest describes an OpenAI-compatible embedding request (with optional MRL dimensions).
type EmbedRequest struct {
	Model      string
	Input      []string
	Dimensions int
}

// EmbedResponse contains ordered float32 embedding vectors matching EmbedRequest.Input.
type EmbedResponse struct {
	Model        string
	Vectors      [][]float32
	PromptTokens int
	TotalTokens  int
}

// Embedder computes vector embeddings via a server-managed upstream.
type Embedder interface {
	Embed(ctx context.Context, req EmbedRequest) (*EmbedResponse, *ProxyError)
}

// RerankRequest describes a document reranking request for a query.
type RerankRequest struct {
	Model     string
	Query     string
	Documents []string
	TopN      int
}

// RerankResult holds the normalized index and relevance score for a single document.
type RerankResult struct {
	Index          int
	RelevanceScore float64
}

// RerankResponse contains the normalized reranking results.
type RerankResponse struct {
	Model   string
	Results []RerankResult
}

// Reranker re-scores candidate documents against a query via a server-managed upstream.
type Reranker interface {
	Rerank(ctx context.Context, req RerankRequest) (*RerankResponse, *ProxyError)
}

var (
	_ Embedder = (*EmbeddingClient)(nil)
	_ Reranker = (*RerankClient)(nil)
)

// EmbeddingClientConfig configures EmbeddingClient.
type EmbeddingClientConfig struct {
	Pool             UpstreamPool
	DefaultModel     string
	UserAgent        string
	MaxAttempts      int
	Timeout          time.Duration
	AllowPrivate     bool
	HTTPClient       *http.Client
	MaxResponseBytes int64
	AuditSink        AuditSink
}

// EmbeddingClient calls OpenAI-compatible `/v1/embeddings` endpoints via UpstreamPool.
type EmbeddingClient struct {
	cfg    EmbeddingClientConfig
	client *http.Client
}

// NewEmbeddingClient creates an EmbeddingClient backed by ssrf.NewSafeHTTPClient.
func NewEmbeddingClient(cfg EmbeddingClientConfig) *EmbeddingClient {
	if cfg.Timeout <= 0 {
		cfg.Timeout = defaultRAGUpstreamTimeout
	}
	if cfg.MaxResponseBytes <= 0 {
		cfg.MaxResponseBytes = defaultEmbeddingMaxBytes
	}
	cfg.MaxAttempts = clampMaxAttempts(cfg.MaxAttempts)
	client := cfg.HTTPClient
	if client == nil {
		client = ssrf.NewSafeHTTPClient(ssrf.Options{
			AllowPrivate:  cfg.AllowPrivate,
			DialTimeout:   minDuration(cfg.Timeout, 10*time.Second),
			ClientTimeout: cfg.Timeout,
		})
	}
	return &EmbeddingClient{
		cfg:    cfg,
		client: client,
	}
}

// Embed computes embeddings for req.Input via the configured UpstreamEmbedding pool.
func (c *EmbeddingClient) Embed(ctx context.Context, req EmbedRequest) (*EmbedResponse, *ProxyError) {
	if len(req.Input) == 0 {
		return nil, &ProxyError{Status: http.StatusBadRequest, Code: ErrCodeValidation, Message: "embedding input 不能为空"}
	}
	if req.Dimensions < 0 {
		return nil, &ProxyError{Status: http.StatusBadRequest, Code: ErrCodeValidation, Message: "embedding dimensions 不能为负数"}
	}
	if c.cfg.Pool == nil {
		c.recordAudit(ctx, "error", "embedding_upstream_unconfigured")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgEmbeddingError}
	}

	reqModel := strings.TrimSpace(req.Model)
	if reqModel == "" {
		reqModel = strings.TrimSpace(c.cfg.DefaultModel)
	}

	maxAttempts := clampMaxAttempts(c.cfg.MaxAttempts)
	var lastErr *ProxyError
	for attempt := 1; attempt <= maxAttempts; attempt++ {
		if ctx.Err() != nil {
			if lastErr != nil {
				return nil, lastErr
			}
			c.recordAudit(ctx, "error", "client_canceled")
			return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgEmbeddingError}
		}
		res, perr, retryable := c.embedOnce(ctx, req, reqModel, attempt)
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

func (c *EmbeddingClient) embedOnce(ctx context.Context, req EmbedRequest, reqModel string, attempt int) (*EmbedResponse, *ProxyError, bool) {
	lease, err := c.cfg.Pool.Acquire(ctx, UpstreamRequest{
		Kind:     UpstreamEmbedding,
		Protocol: string(UpstreamEmbedding),
		Model:    reqModel,
		Attempt:  attempt,
	})
	if err != nil {
		c.recordAudit(ctx, "error", "embedding_upstream_resolve_failed")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgEmbeddingError}, false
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
	effectiveModel := reqModel
	if strings.TrimSpace(target.UpstreamModel) != "" {
		effectiveModel = strings.TrimSpace(target.UpstreamModel)
	}
	if effectiveModel == "" {
		report(UpstreamOutcome{Success: false, Retryable: false, ErrReason: "embedding_missing_model"})
		c.recordAudit(ctx, "error", "embedding_missing_model")
		return nil, &ProxyError{Status: http.StatusBadRequest, Code: ErrCodeValidation, Message: "embedding model 缺失"}, false
	}

	endpointURL, err := resolveEmbeddingEndpointURL(target.URL, c.cfg.AllowPrivate)
	if err != nil {
		report(UpstreamOutcome{Success: false, Retryable: false, ErrReason: "embedding_invalid_url"})
		c.recordAudit(ctx, "error", "embedding_invalid_url")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgEmbeddingError}, false
	}

	bodyMap := map[string]any{
		"model": effectiveModel,
		"input": req.Input,
	}
	if req.Dimensions > 0 {
		bodyMap["dimensions"] = req.Dimensions
	}
	bodyBytes, err := json.Marshal(bodyMap)
	if err != nil {
		report(UpstreamOutcome{Success: false, Retryable: false, ErrReason: "embedding_encode_failed"})
		c.recordAudit(ctx, "error", "embedding_encode_failed")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgEmbeddingError}, false
	}

	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpointURL, bytes.NewReader(bodyBytes))
	if err != nil {
		report(UpstreamOutcome{Success: false, Retryable: false, ErrReason: "embedding_request_build_failed"})
		c.recordAudit(ctx, "error", "embedding_request_build_failed")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgEmbeddingError}, false
	}
	applyJSONAuthHeaders(httpReq, target)
	applyUserAgentHeader(httpReq, c.cfg.UserAgent)

	resp, err := c.client.Do(httpReq)
	if err != nil {
		if isTimeoutErr(err) {
			report(UpstreamOutcome{
				Success:    false,
				StatusCode: http.StatusGatewayTimeout,
				Retryable:  true,
				ErrReason:  "embedding_upstream_timeout",
			})
			c.recordAudit(ctx, "error", "embedding_upstream_timeout")
			return nil, &ProxyError{Status: http.StatusGatewayTimeout, Code: ErrCodeUpstreamTimeout, Message: PublicMsgEmbeddingTimeout}, true
		}
		if ctx.Err() != nil {
			report(UpstreamOutcome{Success: false, StatusCode: 499, Retryable: false, ErrReason: "client_canceled"})
			c.recordAudit(ctx, "error", "client_canceled")
			return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgEmbeddingError}, false
		}
		report(UpstreamOutcome{Success: false, Retryable: true, ErrReason: "embedding_upstream_connect_error"})
		c.recordAudit(ctx, "error", "embedding_upstream_connect_error")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgEmbeddingError}, true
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
		reason := fmt.Sprintf("embedding_upstream_http_%d", resp.StatusCode)
		retryable := isRetryableStatus(resp.StatusCode)
		reportWithAttribution(UpstreamOutcome{
			Success:    false,
			StatusCode: resp.StatusCode,
			Retryable:  retryable,
			ErrReason:  reason,
		})
		c.recordAudit(ctx, "error", reason)
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgEmbeddingError}, retryable
	}

	rawBody, err := ssrf.ReadBodyLimited(resp.Body, c.cfg.MaxResponseBytes)
	if err != nil {
		reason := "embedding_upstream_read_error"
		if errors.Is(err, ssrf.ErrBodyTooLarge) {
			reason = "embedding_upstream_body_too_large"
		}
		reportWithAttribution(UpstreamOutcome{
			Success:    false,
			StatusCode: resp.StatusCode,
			Retryable:  false,
			ErrReason:  reason,
		})
		c.recordAudit(ctx, "error", reason)
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgEmbeddingError}, false
	}

	var payload struct {
		Model string `json:"model"`
		Data  []struct {
			Index     int       `json:"index"`
			Embedding []float32 `json:"embedding"`
		} `json:"data"`
		Usage *struct {
			PromptTokens int `json:"prompt_tokens"`
			TotalTokens  int `json:"total_tokens"`
		} `json:"usage"`
	}
	if err := json.Unmarshal(rawBody, &payload); err != nil || len(payload.Data) != len(req.Input) {
		reportWithAttribution(UpstreamOutcome{
			Success:    false,
			StatusCode: resp.StatusCode,
			Retryable:  false,
			ErrReason:  "embedding_upstream_parse_error",
		})
		c.recordAudit(ctx, "error", "embedding_upstream_parse_error")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgEmbeddingError}, false
	}

	sort.Slice(payload.Data, func(i, j int) bool {
		return payload.Data[i].Index < payload.Data[j].Index
	})
	vectors := make([][]float32, len(payload.Data))
	for i, item := range payload.Data {
		if len(item.Embedding) == 0 {
			reportWithAttribution(UpstreamOutcome{
				Success:    false,
				StatusCode: resp.StatusCode,
				Retryable:  false,
				ErrReason:  "embedding_upstream_empty_vector",
			})
			c.recordAudit(ctx, "error", "embedding_upstream_empty_vector")
			return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgEmbeddingError}, false
		}
		vectors[i] = item.Embedding
	}

	respModel := payload.Model
	if respModel == "" {
		respModel = effectiveModel
	}
	var promptTok, totalTok int
	if payload.Usage != nil {
		promptTok = payload.Usage.PromptTokens
		totalTok = payload.Usage.TotalTokens
	}

	reportWithAttribution(UpstreamOutcome{Success: true, StatusCode: resp.StatusCode})
	return &EmbedResponse{
		Model:        respModel,
		Vectors:      vectors,
		PromptTokens: promptTok,
		TotalTokens:  totalTok,
	}, nil, false
}

func (c *EmbeddingClient) recordAudit(ctx context.Context, decision, reason string) {
	if c.cfg.AuditSink == nil {
		return
	}
	c.cfg.AuditSink.RecordAudit(context.WithoutCancel(ctx), AuditEvent{
		Action:   "rag.embedding",
		Decision: decision,
		Reason:   reason,
	})
}

// RerankClientConfig configures RerankClient.
type RerankClientConfig struct {
	Pool             UpstreamPool
	DefaultModel     string
	UserAgent        string
	MaxAttempts      int
	Timeout          time.Duration
	AllowPrivate     bool
	HTTPClient       *http.Client
	MaxResponseBytes int64
	AuditSink        AuditSink
}

// RerankClient calls standard `/v1/rerank` (and DashScope `output.results`) endpoints via UpstreamPool.
type RerankClient struct {
	cfg    RerankClientConfig
	client *http.Client
}

// NewRerankClient creates a RerankClient backed by ssrf.NewSafeHTTPClient.
func NewRerankClient(cfg RerankClientConfig) *RerankClient {
	if cfg.Timeout <= 0 {
		cfg.Timeout = defaultRAGUpstreamTimeout
	}
	if cfg.MaxResponseBytes <= 0 {
		cfg.MaxResponseBytes = defaultRerankMaxBytes
	}
	cfg.MaxAttempts = clampMaxAttempts(cfg.MaxAttempts)
	client := cfg.HTTPClient
	if client == nil {
		client = ssrf.NewSafeHTTPClient(ssrf.Options{
			AllowPrivate:  cfg.AllowPrivate,
			DialTimeout:   minDuration(cfg.Timeout, 10*time.Second),
			ClientTimeout: cfg.Timeout,
		})
	}
	return &RerankClient{
		cfg:    cfg,
		client: client,
	}
}

// Rerank scores req.Documents against req.Query via the configured UpstreamRerank pool.
func (c *RerankClient) Rerank(ctx context.Context, req RerankRequest) (*RerankResponse, *ProxyError) {
	query := strings.TrimSpace(req.Query)
	if query == "" {
		return nil, &ProxyError{Status: http.StatusBadRequest, Code: ErrCodeValidation, Message: "rerank query 不能为空"}
	}
	if len(req.Documents) == 0 {
		return nil, &ProxyError{Status: http.StatusBadRequest, Code: ErrCodeValidation, Message: "rerank documents 不能为空"}
	}
	if req.TopN < 0 {
		return nil, &ProxyError{Status: http.StatusBadRequest, Code: ErrCodeValidation, Message: "rerank top_n 不能为负数"}
	}
	if c.cfg.Pool == nil {
		c.recordAudit(ctx, "error", "rerank_upstream_unconfigured")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgRerankError}
	}

	reqModel := strings.TrimSpace(req.Model)
	if reqModel == "" {
		reqModel = strings.TrimSpace(c.cfg.DefaultModel)
	}

	maxAttempts := clampMaxAttempts(c.cfg.MaxAttempts)
	var lastErr *ProxyError
	for attempt := 1; attempt <= maxAttempts; attempt++ {
		if ctx.Err() != nil {
			if lastErr != nil {
				return nil, lastErr
			}
			c.recordAudit(ctx, "error", "client_canceled")
			return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgRerankError}
		}
		res, perr, retryable := c.rerankOnce(ctx, req, query, reqModel, attempt)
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

func (c *RerankClient) rerankOnce(ctx context.Context, req RerankRequest, query, reqModel string, attempt int) (*RerankResponse, *ProxyError, bool) {
	lease, err := c.cfg.Pool.Acquire(ctx, UpstreamRequest{
		Kind:     UpstreamRerank,
		Protocol: string(UpstreamRerank),
		Model:    reqModel,
		Attempt:  attempt,
	})
	if err != nil {
		c.recordAudit(ctx, "error", "rerank_upstream_resolve_failed")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgRerankError}, false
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
	effectiveModel := reqModel
	if strings.TrimSpace(target.UpstreamModel) != "" {
		effectiveModel = strings.TrimSpace(target.UpstreamModel)
	}
	if effectiveModel == "" {
		report(UpstreamOutcome{Success: false, Retryable: false, ErrReason: "rerank_missing_model"})
		c.recordAudit(ctx, "error", "rerank_missing_model")
		return nil, &ProxyError{Status: http.StatusBadRequest, Code: ErrCodeValidation, Message: "rerank model 缺失"}, false
	}

	endpointURL, err := resolveRerankEndpointURL(target.URL, c.cfg.AllowPrivate)
	if err != nil {
		report(UpstreamOutcome{Success: false, Retryable: false, ErrReason: "rerank_invalid_url"})
		c.recordAudit(ctx, "error", "rerank_invalid_url")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgRerankError}, false
	}

	bodyMap := map[string]any{
		"model":     effectiveModel,
		"query":     query,
		"documents": req.Documents,
	}
	if req.TopN > 0 {
		bodyMap["top_n"] = req.TopN
	}
	bodyBytes, err := json.Marshal(bodyMap)
	if err != nil {
		report(UpstreamOutcome{Success: false, Retryable: false, ErrReason: "rerank_encode_failed"})
		c.recordAudit(ctx, "error", "rerank_encode_failed")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgRerankError}, false
	}

	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpointURL, bytes.NewReader(bodyBytes))
	if err != nil {
		report(UpstreamOutcome{Success: false, Retryable: false, ErrReason: "rerank_request_build_failed"})
		c.recordAudit(ctx, "error", "rerank_request_build_failed")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgRerankError}, false
	}
	applyJSONAuthHeaders(httpReq, target)
	applyUserAgentHeader(httpReq, c.cfg.UserAgent)

	resp, err := c.client.Do(httpReq)
	if err != nil {
		if isTimeoutErr(err) {
			report(UpstreamOutcome{
				Success:    false,
				StatusCode: http.StatusGatewayTimeout,
				Retryable:  true,
				ErrReason:  "rerank_upstream_timeout",
			})
			c.recordAudit(ctx, "error", "rerank_upstream_timeout")
			return nil, &ProxyError{Status: http.StatusGatewayTimeout, Code: ErrCodeUpstreamTimeout, Message: PublicMsgRerankTimeout}, true
		}
		if ctx.Err() != nil {
			report(UpstreamOutcome{Success: false, StatusCode: 499, Retryable: false, ErrReason: "client_canceled"})
			c.recordAudit(ctx, "error", "client_canceled")
			return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgRerankError}, false
		}
		report(UpstreamOutcome{Success: false, Retryable: true, ErrReason: "rerank_upstream_connect_error"})
		c.recordAudit(ctx, "error", "rerank_upstream_connect_error")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgRerankError}, true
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
		reason := fmt.Sprintf("rerank_upstream_http_%d", resp.StatusCode)
		retryable := isRetryableStatus(resp.StatusCode)
		reportWithAttribution(UpstreamOutcome{
			Success:    false,
			StatusCode: resp.StatusCode,
			Retryable:  retryable,
			ErrReason:  reason,
		})
		c.recordAudit(ctx, "error", reason)
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgRerankError}, retryable
	}

	rawBody, err := ssrf.ReadBodyLimited(resp.Body, c.cfg.MaxResponseBytes)
	if err != nil {
		reason := "rerank_upstream_read_error"
		if errors.Is(err, ssrf.ErrBodyTooLarge) {
			reason = "rerank_upstream_body_too_large"
		}
		reportWithAttribution(UpstreamOutcome{
			Success:    false,
			StatusCode: resp.StatusCode,
			Retryable:  false,
			ErrReason:  reason,
		})
		c.recordAudit(ctx, "error", reason)
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgRerankError}, false
	}

	type rawRerankItem struct {
		Index          int      `json:"index"`
		RelevanceScore *float64 `json:"relevance_score"`
		Score          *float64 `json:"score"`
	}
	var payload struct {
		Model   string          `json:"model"`
		Results []rawRerankItem `json:"results"`
		Output  *struct {
			Results []rawRerankItem `json:"results"`
		} `json:"output"`
	}
	if err := json.Unmarshal(rawBody, &payload); err != nil {
		reportWithAttribution(UpstreamOutcome{
			Success:    false,
			StatusCode: resp.StatusCode,
			Retryable:  false,
			ErrReason:  "rerank_upstream_parse_error",
		})
		c.recordAudit(ctx, "error", "rerank_upstream_parse_error")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgRerankError}, false
	}

	var items []rawRerankItem
	switch {
	case payload.Results != nil:
		items = payload.Results
	case payload.Output != nil && payload.Output.Results != nil:
		items = payload.Output.Results
	default:
		reportWithAttribution(UpstreamOutcome{
			Success:    false,
			StatusCode: resp.StatusCode,
			Retryable:  false,
			ErrReason:  "rerank_upstream_parse_error",
		})
		c.recordAudit(ctx, "error", "rerank_upstream_parse_error")
		return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgRerankError}, false
	}

	results := make([]RerankResult, 0, len(items))
	for _, item := range items {
		if item.Index < 0 || item.Index >= len(req.Documents) {
			reportWithAttribution(UpstreamOutcome{
				Success:    false,
				StatusCode: resp.StatusCode,
				Retryable:  false,
				ErrReason:  "rerank_upstream_invalid_index",
			})
			c.recordAudit(ctx, "error", "rerank_upstream_invalid_index")
			return nil, &ProxyError{Status: http.StatusBadGateway, Code: ErrCodeUpstreamError, Message: PublicMsgRerankError}, false
		}
		var score float64
		if item.RelevanceScore != nil {
			score = *item.RelevanceScore
		} else if item.Score != nil {
			score = *item.Score
		}
		results = append(results, RerankResult{
			Index:          item.Index,
			RelevanceScore: score,
		})
	}

	respModel := payload.Model
	if respModel == "" {
		respModel = effectiveModel
	}

	reportWithAttribution(UpstreamOutcome{Success: true, StatusCode: resp.StatusCode})
	return &RerankResponse{
		Model:   respModel,
		Results: results,
	}, nil, false
}

func (c *RerankClient) recordAudit(ctx context.Context, decision, reason string) {
	if c.cfg.AuditSink == nil {
		return
	}
	c.cfg.AuditSink.RecordAudit(context.WithoutCancel(ctx), AuditEvent{
		Action:   "rag.rerank",
		Decision: decision,
		Reason:   reason,
	})
}

func resolveEmbeddingEndpointURL(rawURL string, allowPrivate bool) (string, error) {
	u, err := ssrf.ValidateURL(rawURL, allowPrivate)
	if err != nil {
		return "", err
	}
	trimmedPath := strings.TrimRight(u.Path, "/")
	if strings.HasSuffix(trimmedPath, "/embeddings") {
		// already full endpoint
	} else if strings.HasSuffix(trimmedPath, "/v1") {
		u.Path = trimmedPath + "/embeddings"
	} else if trimmedPath == "" {
		u.Path = "/v1/embeddings"
	}
	return u.String(), nil
}

func resolveRerankEndpointURL(rawURL string, allowPrivate bool) (string, error) {
	u, err := ssrf.ValidateURL(rawURL, allowPrivate)
	if err != nil {
		return "", err
	}
	trimmedPath := strings.TrimRight(u.Path, "/")
	if strings.HasSuffix(trimmedPath, "/rerank") {
		// already full endpoint
	} else if strings.HasSuffix(trimmedPath, "/v1") {
		u.Path = trimmedPath + "/rerank"
	} else if trimmedPath == "" {
		u.Path = "/v1/rerank"
	}
	return u.String(), nil
}

func applyJSONAuthHeaders(req *http.Request, target UpstreamTarget) {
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
}
