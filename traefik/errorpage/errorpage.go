// Package errorpage serves error pages from the Traefik config, because Traefik
// cannot return a fixed response itself. A request for /502 gets a 502 response.
package errorpage

import (
	"context"
	"fmt"
	"net/http"
	"strconv"
	"strings"
)

// Config is set in dynamic.yaml. $status and $message are replaced in HTML.
type Config struct {
	HTML     string            `json:"html,omitempty"`
	Messages map[string]string `json:"messages,omitempty"`
	Default  string            `json:"default,omitempty"`
}

// CreateConfig is called by Traefik.
func CreateConfig() *Config {
	return &Config{Messages: map[string]string{}}
}

type handler struct{ config *Config }

// New is called by Traefik.
func New(_ context.Context, _ http.Handler, config *Config, name string) (http.Handler, error) {
	if config.HTML == "" {
		return nil, fmt.Errorf("%s: html is empty", name)
	}
	return &handler{config: config}, nil
}

func (h *handler) ServeHTTP(rw http.ResponseWriter, req *http.Request) {
	status, err := strconv.Atoi(strings.Trim(req.URL.Path, "/"))
	if err != nil || status < 400 || status > 599 {
		status = http.StatusNotFound
	}
	code := strconv.Itoa(status)

	contentType := "text/plain; charset=utf-8"
	body := code + " " + http.StatusText(status) + "\n"
	if strings.Contains(req.Header.Get("Accept"), "text/html") {
		message, ok := h.config.Messages[code]
		if !ok {
			message = h.config.Default
		}
		contentType = "text/html; charset=utf-8"
		body = strings.NewReplacer("$status", code, "$message", message).Replace(h.config.HTML)
	}

	rw.Header().Set("Content-Type", contentType)
	rw.Header().Set("Cache-Control", "no-store")
	rw.Header().Set("Content-Length", strconv.Itoa(len(body)))
	rw.WriteHeader(status)
	if req.Method != http.MethodHead {
		_, _ = rw.Write([]byte(body))
	}
}
