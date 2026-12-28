package cli

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/feerichnii/vps_manager/server/internal/apply"
	"github.com/feerichnii/vps_manager/server/internal/node"
	"github.com/feerichnii/vps_manager/server/internal/paths"
)

func setSocksPort(t *testing.T, root string, port int) {
	t.Helper()
	p := paths.Paths{Root: root}
	n, err := node.Read(p.Node())
	if err != nil {
		t.Fatal(err)
	}
	n.SocksPort = port
	if err := node.Save(p.Node(), n); err != nil {
		t.Fatal(err)
	}
}

func operation(t *testing.T, root, id string) *apply.Journal {
	t.Helper()
	j, err := apply.ReadOperation(paths.Paths{Root: root}.Operations(), id)
	if err != nil {
		t.Fatal(err)
	}
	return j
}

// Порт A→B через node.yaml: B не поднялся, откат проверяет готовность на A и сообщает rolled_back.
func TestApplyPortChangeRollsBackToReadyOldPort(t *testing.T) {
	e := newApplyEnv(t)
	p := paths.Paths{Root: e.root}
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	onA, _ := os.ReadFile(p.Mihomo())
	setSocksPort(t, e.root, freePort(t))

	code, out := run(t, e.root, "apply", "--json")

	errObj := decodeError(t, out)
	if code == 0 || errObj["code"] != "reload_failed_rolled_back" {
		t.Fatalf("код %d: %s", code, out)
	}
	if now, _ := os.ReadFile(p.Mihomo()); string(now) != string(onA) {
		t.Fatal("конфиг с портом A не возвращён")
	}
	id, _ := errObj["operation_id"].(string)
	if j := operation(t, e.root, id); j.Phase != apply.PhaseRolledBack {
		t.Fatalf("журнал %+v", j)
	}
	if fi, err := os.Stat(p.Operations()); err != nil || fi.Mode().Perm() != 0o700 {
		t.Fatalf("каталог журналов: %v %v", fi, err)
	}
	// после отката узел здоров на A
	if _, st := run(t, e.root, "status", "--json"); !strings.Contains(st, `"runtime_state": "healthy"`) {
		t.Fatalf("status: %s", st)
	}
}

const crashedID = "op-20261228T120000.000Z-0123456789ab"

// crashedApply оставляет след apply, убитого после rename: на диске next, в снимке prev.
func crashedApply(t *testing.T, root string, phase apply.Phase, prev, next []byte) {
	t.Helper()
	p := paths.Paths{Root: root}
	dir := filepath.Join(p.Operations(), crashedID)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	j, _ := json.Marshal(map[string]any{
		"id": crashedID, "kind": "apply", "phase": phase, "had_previous": true, "was_running": true,
		"started_at": "2026-12-28T12:00:00Z", "updated_at": "2026-12-28T12:00:01Z",
	})
	writeFile(t, filepath.Join(dir, "journal.json"), string(j), 0o600)
	writeFile(t, filepath.Join(dir, "previous.yaml"), string(prev), 0o600)
	writeFile(t, p.Mihomo(), string(next), 0o640)
}

func withSocksPort(t *testing.T, cfg []byte, port int) []byte {
	t.Helper()
	out := []byte(strings.Replace(string(cfg), "socks-port: ", fmt.Sprintf("socks-port: %d\n#", port), 1))
	if string(out) == string(cfg) {
		t.Fatal("socks-port не найден")
	}
	return out
}

func TestInterruptedApplyIsReconciledByNextMutation(t *testing.T) {
	e := newApplyEnv(t)
	p := paths.Paths{Root: e.root}
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	good, _ := os.ReadFile(p.Mihomo())
	crashedApply(t, e.root, apply.PhaseReplaced, good, withSocksPort(t, good, freePort(t)))
	os.Remove(e.sysLog)

	code, out := run(t, e.root, "rules", "replace", "--file", ruleFile(t, `{"default":"direct","rules":[]}`), "--force", "--json")

	if code != 0 {
		t.Fatalf("код %d: %s", code, out)
	}
	if now, _ := os.ReadFile(p.Mihomo()); string(now) != string(good) {
		t.Fatal("снимок не возвращён")
	}
	if log, _ := os.ReadFile(e.sysLog); strings.TrimSpace(string(log)) != "restart selfvpn-mihomo.service" {
		t.Fatalf("systemctl: %q", log)
	}
	if j := operation(t, e.root, crashedID); j.Phase != apply.PhaseRolledBack {
		t.Fatalf("журнал %+v", j)
	}
	if _, err := os.Stat(filepath.Join(p.Operations(), crashedID, "previous.yaml")); !os.IsNotExist(err) {
		t.Fatal("снимок с секретом остался")
	}
}

// Снимок не поднимается (его порт никто не слушает): мутации блокируются recovery_required,
// apply как явная починка проходит и закрывает застрявшую операцию.
func TestUnrecoverableOperationBlocksMutationsButNotApply(t *testing.T) {
	e := newApplyEnv(t)
	p := paths.Paths{Root: e.root}
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	good, _ := os.ReadFile(p.Mihomo())
	crashedApply(t, e.root, apply.PhaseReplaced, withSocksPort(t, good, freePort(t)), good)
	rulesBefore, _ := os.ReadFile(p.Rules())

	code, out := run(t, e.root, "rules", "replace", "--file", ruleFile(t, `{"default":"direct","rules":[]}`), "--force", "--json")

	errObj := decodeError(t, out)
	if code == 0 || errObj["code"] != "recovery_required" || errObj["operation_id"] != crashedID {
		t.Fatalf("код %d: %s", code, out)
	}
	if now, _ := os.ReadFile(p.Rules()); string(now) != string(rulesBefore) {
		t.Fatal("rules.yaml изменён при незавершённой операции")
	}
	if j := operation(t, e.root, crashedID); j.Phase != apply.PhaseRecoveryRequired {
		t.Fatalf("журнал %+v", j)
	}

	code, out = run(t, e.root, "apply", "--json")

	if code != 0 {
		t.Fatalf("apply как починка: код %d: %s", code, out)
	}
	if j := operation(t, e.root, crashedID); j.Phase != apply.PhaseSuperseded {
		t.Fatalf("журнал %+v", j)
	}
	if code, out := run(t, e.root, "rules", "replace", "--file", ruleFile(t, `{"default":"direct","rules":[]}`), "--force", "--json"); code != 0 {
		t.Fatalf("после починки: %s", out)
	}
}

// Fresh install: mihomo не стартует — конфига нет и служба остановлена, как было до установки.
func TestInstallFreshFailureRestoresAbsentService(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	writeFile(t, filepath.Join(e.state, "fail.restart"), "", 0o644)

	code, out := run(t, e.root, "install", "--role", "egress", "--release-dir", makeRelease(t, 1, "v1.19.2", true), "--socks-port", fmt.Sprint(e.port))

	if code == 0 || decodeError(t, out)["code"] != "reload_failed_rolled_back" {
		t.Fatalf("код %d: %s", code, out)
	}
	if _, err := os.Stat(p.Mihomo()); !os.IsNotExist(err) {
		t.Fatal("конфиг mihomo остался")
	}
	if _, err := os.Stat(filepath.Join(e.state, "active."+paths.MihomoUnit)); !os.IsNotExist(err) {
		t.Fatal("служба осталась запущенной")
	}
	lines := e.logLines(t)
	if countLines(lines, "stop selfvpn-mihomo.service") != 1 || countLines(lines, "enable") != 0 {
		t.Fatalf("systemctl: %v", lines)
	}
}
