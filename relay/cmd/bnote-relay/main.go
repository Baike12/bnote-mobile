// Command bnote-relay is the stateless WebSocket relay between the iPhone and
// the Mac. It routes opaque frames inside rooms; it never reads, decrypts or
// stores payloads.
package main

import (
	"context"
	"errors"
	"flag"
	"log"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"bnote-mobile/relay/internal/hub"
)

func main() {
	addr := flag.String("addr", "127.0.0.1:8095", "listen address")
	trustProxy := flag.Bool("trust-proxy", true, "read the client IP from X-Real-IP (the relay listens on loopback behind nginx)")
	flag.Parse()

	logger := log.New(os.Stderr, "bnote-relay ", log.LstdFlags|log.LUTC)
	s := newServer(hub.New(hub.DefaultLimits()), logger, *trustProxy)

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	go s.sweepLoop(ctx, 10*time.Minute)

	srv := &http.Server{
		Addr:              *addr,
		Handler:           s.handler(),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	go func() {
		logger.Printf("listening on %s", *addr)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			logger.Printf("listen: %v", err)
			stop()
		}
	}()

	<-ctx.Done()
	shutdown, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = srv.Shutdown(shutdown)
	logger.Printf("stopped")
}
