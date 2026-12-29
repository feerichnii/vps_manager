package mihomoapi

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
)

func TestResolveFollowsGroups(t *testing.T) {
	proxies := map[string]Proxy{
		"egress":   {Now: "backup"},
		"backup":   {Now: "proxy"},
		"proxy":    {Now: ""},
		"endpoint": {Type: "Socks5"},
	}
	if got := Resolve(proxies, "egress"); got != "proxy" {
		t.Fatalf("resolve = %q, want proxy", got)
	}
	if got := Resolve(proxies, "endpoint"); got != "endpoint" {
		t.Fatalf("resolve leaf = %q", got)
	}
}

func TestLastDelay(t *testing.T) {
	if got := (Proxy{}).LastDelay(); got != 0 {
		t.Fatalf("empty history delay = %d", got)
	}
	if got := (Proxy{History: []Delay{{Delay: 12}, {Delay: 33}}}).LastDelay(); got != 33 {
		t.Fatalf("last delay = %d, want 33", got)
	}
}

func TestClientParsesProxiesAndConfigs(t *testing.T) {
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer s3cr3t" {
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		switch r.URL.Path {
		case "/proxies":
			w.Write([]byte(`{"proxies":{"egress":{"type":"Fallback","now":"egress-1","all":["egress-1"],"history":[{"delay":41}]}}}`))
		case "/configs":
			w.Write([]byte(`{"socks-port":1080,"mixed-port":0}`))
		default:
			http.NotFound(w, r)
		}
	})
	srv := httptest.NewServer(handler)
	t.Cleanup(srv.Close)
	port := strings.TrimPrefix(srv.URL, "http://127.0.0.1:")
	c := &Client{Port: mustAtoi(t, port), Secret: "s3cr3t", HTTP: srv.Client()}

	proxies, err := c.Proxies(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if got := proxies["egress"].LastDelay(); got != 41 {
		t.Fatalf("delay = %d", got)
	}
	cfg, err := c.Configs(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if cfg.SocksPort != 1080 {
		t.Fatalf("socks-port = %d", cfg.SocksPort)
	}
}

func TestClientErrors(t *testing.T) {
	cases := []struct {
		name   string
		status int
		body   string
		want   error
	}{
		{name: "unauthorized", status: http.StatusUnauthorized, body: "no", want: ErrUnauthorized},
		{name: "forbidden", status: http.StatusForbidden, body: "no", want: ErrUnauthorized},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				http.Error(w, tc.body, tc.status)
			}))
			t.Cleanup(srv.Close)
			port := strings.TrimPrefix(srv.URL, "http://127.0.0.1:")
			c := &Client{Port: mustAtoi(t, port), HTTP: srv.Client()}
			_, err := c.Configs(context.Background())
			if !errors.Is(err, tc.want) {
				t.Fatalf("error = %v, want %v", err, tc.want)
			}
		})
	}

	t.Run("bad json", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Write([]byte("{bad"))
		}))
		t.Cleanup(srv.Close)
		port := strings.TrimPrefix(srv.URL, "http://127.0.0.1:")
		c := &Client{Port: mustAtoi(t, port), HTTP: srv.Client()}
		_, err := c.Proxies(context.Background())
		if err == nil || !strings.Contains(err.Error(), "не разобран") {
			t.Fatalf("unexpected error: %v", err)
		}
	})

	t.Run("unexpected status", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			http.Error(w, "oops", http.StatusBadGateway)
		}))
		t.Cleanup(srv.Close)
		port := strings.TrimPrefix(srv.URL, "http://127.0.0.1:")
		c := &Client{Port: mustAtoi(t, port), HTTP: srv.Client()}
		_, err := c.Configs(context.Background())
		if err == nil || !strings.Contains(err.Error(), "502") {
			t.Fatalf("unexpected error: %v", err)
		}
	})
}

func mustAtoi(t *testing.T, s string) int {
	t.Helper()
	n, err := strconv.Atoi(s)
	if err != nil {
		t.Fatal(err)
	}
	return n
}
