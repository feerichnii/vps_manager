package cli

import (
	"encoding/json"
	"os"
	"strings"
	"testing"

	"github.com/feerichnii/vps_manager/server/internal/envfile"
	"github.com/feerichnii/vps_manager/server/internal/paths"
	"github.com/feerichnii/vps_manager/server/internal/render"
)

type secretView struct {
	Changed       bool  `json:"changed"`
	Pending       bool  `json:"pending"`
	SecretChanged *bool `json:"secret_changed"`
}

func secretState(t *testing.T, root, cmd string) (secretView, string) {
	t.Helper()
	code, out := run(t, root, cmd, "--json")
	if code != 0 {
		t.Fatalf("%s: код %d: %s", cmd, code, out)
	}
	var v secretView
	if err := json.Unmarshal([]byte(out), &v); err != nil {
		t.Fatal(err)
	}
	return v, out
}

func expectSecretChanged(t *testing.T, root string, want *bool, pending bool) {
	t.Helper()
	diff, out := secretState(t, root, "diff")
	status, sout := secretState(t, root, "status")
	same := func(a, b *bool) bool { return a == nil && b == nil || a != nil && b != nil && *a == *b }
	if !same(diff.SecretChanged, want) || !same(status.SecretChanged, want) || diff.Pending != pending {
		t.Fatalf("ожидалось secret_changed=%v pending=%v\ndiff: %s\nstatus: %s", fmtBool(want), pending, out, sout)
	}
	for _, s := range []string{out, sout} {
		if strings.Contains(s, "test-controller-secret") || strings.Contains(s, "hunter2") {
			t.Fatalf("значение секрета в выводе: %s", s)
		}
	}
}

func fmtBool(b *bool) string {
	if b == nil {
		return "<нет>"
	}
	if *b {
		return "true"
	}
	return "false"
}

func ptr(b bool) *bool { return &b }

func generation(t *testing.T, root string) string {
	t.Helper()
	vars, err := envfile.Load(paths.Paths{Root: root}.Env())
	if err != nil {
		t.Fatal(err)
	}
	return vars[render.SecretsGenerationEnv]
}

func setProxy(t *testing.T, root, value string) string {
	t.Helper()
	code, out := run(t, root, "secret", "set", "--name", "PROXY_URL", "--file", secretFile(t, value), "--json")
	if code != 0 {
		t.Fatalf("код %d: %s", code, out)
	}
	return out
}

func TestSecretOnlyChangeIsPendingUntilApplied(t *testing.T) {
	e := newApplyEnv(t)
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	expectSecretChanged(t, e.root, ptr(false), false)
	gen := generation(t, e.root)

	setProxy(t, e.root, "http://u:hunter2@proxy.example:8080")
	expectSecretChanged(t, e.root, ptr(true), true)
	afterSet := generation(t, e.root)
	if afterSet == gen {
		t.Fatal("поколение не выросло после set")
	}

	if out := setProxy(t, e.root, "http://u:hunter2@proxy.example:8080"); !strings.Contains(out, `"changed": false`) || generation(t, e.root) != afterSet {
		t.Fatalf("тот же set изменил поколение: %s", out)
	}
	var repeat secretView
	if err := json.Unmarshal([]byte(setProxy(t, e.root, "http://u:hunter2@proxy.example:8080")), &repeat); err != nil {
		t.Fatal(err)
	}
	if repeat.Changed || !repeat.Pending {
		t.Fatalf("повторный set до apply должен быть changed=false pending=true: %+v", repeat)
	}

	code, out := run(t, e.root, "apply", "--json")
	if code != 0 {
		t.Fatal(out)
	}
	expectSecretChanged(t, e.root, ptr(false), false)
	var after secretView
	if err := json.Unmarshal([]byte(setProxy(t, e.root, "http://u:hunter2@proxy.example:8080")), &after); err != nil {
		t.Fatal(err)
	}
	if after.Changed || after.Pending {
		t.Fatalf("повторный set после apply должен быть changed=false pending=false: %+v", after)
	}
	var res struct {
		OperationID string `json:"operation_id"`
	}
	_ = json.Unmarshal([]byte(out), &res)
	if j := operation(t, e.root, res.OperationID); j.SecretsGeneration != afterSet {
		t.Fatalf("журнал применил поколение %q, want %q", j.SecretsGeneration, afterSet)
	}

	if code, out := run(t, e.root, "secret", "unset", "--name", "PROXY_URL", "--json"); code != 0 {
		t.Fatal(out)
	}
	expectSecretChanged(t, e.root, ptr(true), true)
	if generation(t, e.root) == afterSet {
		t.Fatal("поколение не выросло после unset")
	}
}

func TestFailedApplyKeepsSecretPending(t *testing.T) {
	e := newApplyEnv(t)
	p := paths.Paths{Root: e.root}
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	applied, _ := os.ReadFile(p.Mihomo())
	setProxy(t, e.root, "http://proxy.example:8080")
	writeFile(t, p.MihomoBin(), "#!/bin/sh\nexit 1\n", 0o755)

	if code, _ := run(t, e.root, "apply", "--json"); code == 0 {
		t.Fatal("ожидалась ошибка")
	}

	if now, _ := os.ReadFile(p.Mihomo()); string(now) != string(applied) {
		t.Fatal("конфиг изменён неудачным apply")
	}
	expectSecretChanged(t, e.root, ptr(true), true)
}

// Секрет и поколение пишутся одной атомарной заменой env: сбой записи не оставляет одно без другого.
func TestSecretWriteFailureKeepsValueAndGenerationTogether(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("тест на EACCES невалиден под root")
	}
	e := newApplyEnv(t)
	p := paths.Paths{Root: e.root}
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	before, _ := os.ReadFile(p.Env())
	if err := os.Chmod(p.Etc(), 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(p.Etc(), 0o750) })

	code, _ := run(t, e.root, "secret", "set", "--name", "PROXY_URL", "--file", secretFile(t, "http://proxy.example:8080"), "--json")

	os.Chmod(p.Etc(), 0o750)
	if code == 0 {
		t.Fatal("ожидалась ошибка записи")
	}
	if now, _ := os.ReadFile(p.Env()); string(now) != string(before) {
		t.Fatalf("env изменён частично:\n%s", now)
	}
	expectSecretChanged(t, e.root, ptr(false), false)
}

// Узел до поколений: env без поколения, конфиг без метки — неизвестно, pending true; apply назначает
// первое поколение, не меняя значений, и после него всё известно.
func TestLegacyNodeSecretStateUnknownUntilApply(t *testing.T) {
	e := newApplyEnv(t)
	p := paths.Paths{Root: e.root}
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	cfg, _ := os.ReadFile(p.Mihomo())
	var legacyCfg []string
	for _, line := range strings.SplitAfter(string(cfg), "\n") {
		if !strings.Contains(line, render.SecretsGenerationKey) {
			legacyCfg = append(legacyCfg, line)
		}
	}
	writeFile(t, p.Mihomo(), strings.Join(legacyCfg, ""), 0o640)
	writeFile(t, p.Env(), "MIHOMO_SECRET=test-controller-secret\n", 0o640)

	expectSecretChanged(t, e.root, nil, true)

	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	if env, _ := os.ReadFile(p.Env()); string(env) != "MIHOMO_SECRET=test-controller-secret\n"+render.SecretsGenerationEnv+"=1\n" {
		t.Fatalf("env после миграции: %q", env)
	}
	expectSecretChanged(t, e.root, ptr(false), false)
}
