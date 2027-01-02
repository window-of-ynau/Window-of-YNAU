package main

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/window-of-ynau/yunong/server/internal/config"
	"github.com/window-of-ynau/yunong/server/internal/httpapi"
	"github.com/window-of-ynau/yunong/server/internal/pg"
)

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{
		Level: slog.LevelInfo,
	}))
	slog.SetDefault(logger)

	cfg, err := config.Load()
	if err != nil {
		logger.Error("配置校验失败，拒绝启动", "err", err)
		os.Exit(1)
	}

	logger.Info("云农服务端启动中",
		"bind", cfg.BindAddr,
		"version", cfg.Version,
		"db_configured", cfg.DatabaseURL != "",
		"cfg", cfg,
	)

	var store pg.Store
	if cfg.DatabaseURL != "" {
		initCtx, cancelInit := context.WithTimeout(context.Background(), 15*time.Second)
		pgStore, err := pg.NewPGStore(initCtx, cfg.DatabaseURL)
		cancelInit()
		if err != nil {
			logger.Error("数据库连接或 schema 校验失败，拒绝启动", "err", err)
			os.Exit(1)
		}
		store = pgStore
	} else {
		logger.Warn("未配置 DATABASE_URL，运行于无库冒烟模式（/readyz 返回 db=not_configured）")
		store = pg.NewMemoryStore()
	}
	defer store.Close()

	deps, cleanup, err := httpapi.NewDefaultDependencies(cfg, store, logger)
	if err != nil {
		logger.Error("初始化服务依赖失败，拒绝启动", "err", err)
		os.Exit(1)
	}

	router := httpapi.NewRouter(deps)
	srv := &http.Server{
		Addr:              cfg.BindAddr,
		Handler:           router,
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	sigCtx, stopSignals := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stopSignals()

	errCh := make(chan error, 1)
	go func() {
		logger.Info("HTTP 服务已开始监听", "addr", cfg.BindAddr)
		if serveErr := srv.ListenAndServe(); serveErr != nil && !errors.Is(serveErr, http.ErrServerClosed) {
			errCh <- serveErr
		}
		close(errCh)
	}()

	select {
	case serveErr := <-errCh:
		if serveErr != nil {
			logger.Error("HTTP 服务异常退出", "err", serveErr)
			shutdownCtx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			_ = cleanup(shutdownCtx)
			cancel()
			os.Exit(1)
		}
	case <-sigCtx.Done():
		logger.Info("收到退出信号，开始优雅停机")
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()

		if err := srv.Shutdown(shutdownCtx); err != nil {
			logger.Error("HTTP 停机超时或失败", "err", err)
		}
		if err := cleanup(shutdownCtx); err != nil {
			logger.Error("审计队列刷新超时", "err", err)
		}
		logger.Info("云农服务端已优雅退出")
	}
}
