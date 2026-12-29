package cli

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

// Smoke с настоящим бинарником mihomo (в CI закреплён по digest): проверяет, что собранный конфиг
// проходит `mihomo -t` этой версии и что install/apply/status отвечают по контракту. systemd и
// readiness здесь поддельные (newInstallEnv), поэтому сам mihomo не запускается: это не e2e
// рантайма и трафика. Тот проверяется на стенде (docs/RECOVERY.md, приёмка).
func TestInstallApplySmokeWithRealMihomo(t *testing.T) {
	real := os.Getenv("REAL_MIHOMO_BIN")
	if real == "" {
		t.Skip("set REAL_MIHOMO_BIN to run the real-mihomo smoke test")
	}
	if _, err := os.Stat(real); err != nil {
		t.Fatalf("REAL_MIHOMO_BIN: %v", err)
	}

	e := newInstallEnv(t)
	rel := t.TempDir()
	writeFile(t, filepath.Join(rel, "rulesd"),
		"#!/bin/sh\necho '{\"api\":1,\"rulesd\":\"0.3.0\",\"mihomo\":\"\",\"installed\":false,\"role\":\"\"}'\n", 0o755)
	bin, err := os.ReadFile(real)
	if err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(rel, "mihomo"), string(bin), 0o755)

	// Порт — тот, на котором отвечает поддельная готовность; иначе install честно откатывается.
	code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", rel, "--socks-port", fmt.Sprint(e.port), "--json")
	if code != 0 {
		t.Fatalf("install failed: %s", out)
	}
	var inst struct {
		Steps []struct {
			Name    string `json:"name"`
			Changed bool   `json:"changed"`
		} `json:"steps"`
	}
	if err := json.Unmarshal([]byte(out), &inst); err != nil {
		t.Fatalf("install: не JSON: %v\n%s", err, out)
	}
	applied := false
	for _, s := range inst.Steps {
		if s.Name == "apply" && s.Changed {
			applied = true
		}
	}
	if !applied {
		t.Fatalf("install не применил конфиг: %s", out)
	}

	code, out = run(t, e.root, "apply", "--json")
	if code != 0 {
		t.Fatalf("apply failed: %s", out)
	}
	var res struct {
		Changed       bool   `json:"changed"`
		ConfigChanged *bool  `json:"config_changed"`
		RuntimeState  string `json:"runtime_state"`
	}
	if err := json.Unmarshal([]byte(out), &res); err != nil {
		t.Fatalf("apply: не JSON: %v\n%s", err, out)
	}
	if res.Changed || res.ConfigChanged == nil || *res.ConfigChanged || res.RuntimeState != "healthy" {
		t.Fatalf("повторный apply должен быть no-op healthy: %s", out)
	}

	code, out = run(t, e.root, "status", "--json")
	if code != 0 {
		t.Fatalf("status failed: %s", out)
	}
	var st struct {
		Role         string `json:"role"`
		RuntimeState string `json:"runtime_state"`
	}
	if err := json.Unmarshal([]byte(out), &st); err != nil || st.Role != "ingress" || st.RuntimeState != "healthy" {
		t.Fatalf("status: %v\n%s", err, out)
	}
}
