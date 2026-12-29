package cli

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/apply"
	"github.com/feerichnii/vps_manager/server/internal/fsutil"
	"github.com/feerichnii/vps_manager/server/internal/paths"
)

const (
	clientOp = "op-20261228T130000.000Z-aaaabbbbcccc"
	otherOp  = "op-20261228T130100.000Z-ddddeeeeffff"
)

type opStatus struct {
	Operation struct {
		ID       string          `json:"id"`
		Kind     string          `json:"kind"`
		Phase    string          `json:"phase"`
		Finished bool            `json:"finished"`
		Problem  string          `json:"problem"`
		Error    *map[string]any `json:"error"`
		Result   json.RawMessage `json:"result"`
	} `json:"operation"`
	Running bool `json:"running"`
}

func status(t *testing.T, root, id string) opStatus {
	t.Helper()
	code, out := run(t, root, "operation", id, "--json")
	if code != 0 {
		t.Fatalf("operation %s: код %d: %s", id, code, out)
	}
	var s opStatus
	if err := json.Unmarshal([]byte(out), &s); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	return s
}

func replaceAndApply(t *testing.T, root, domain string, args ...string) (int, string) {
	t.Helper()
	if code, out := run(t, root, "rules", "replace", "--file", ruleFile(t, `{"default":"direct","rules":[{"match":"domain_suffix","value":"`+domain+`","outbound":"direct"}]}`), "--force", "--json"); code != 0 {
		t.Fatalf("%s", out)
	}
	return run(t, root, append([]string{"apply", "--json"}, args...)...)
}

// Ответ потерян после commit: статус по ID отдаёт committed и тот же ответ, повтор ID не перезапускает mihomo.
func TestLostAnswerAfterCommitIsRecoveredByOperationID(t *testing.T) {
	e := newApplyEnv(t)
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	code, first := replaceAndApply(t, e.root, "a.example", "--operation-id", clientOp)
	if code != 0 {
		t.Fatalf("%s", first)
	}
	os.Remove(e.sysLog)

	s := status(t, e.root, clientOp)
	var got, want map[string]any
	_ = json.Unmarshal(s.Operation.Result, &got)
	_ = json.Unmarshal([]byte(first), &want)
	if s.Operation.Phase != "committed" || !s.Operation.Finished || s.Running || got["operation_id"] != clientOp || got["revision"] != want["revision"] {
		t.Fatalf("статус %+v: %s", s, s.Operation.Result)
	}

	code, again := run(t, e.root, "apply", "--operation-id", clientOp, "--json")

	if code != 0 || strings.TrimSpace(again) != strings.TrimSpace(first) {
		t.Fatalf("повтор ID: код %d\n%s\nбыло:\n%s", code, again, first)
	}
	if calls := systemctlCalls(t, e); calls != "" {
		t.Fatalf("повтор ID тронул mihomo: %q", calls)
	}
}

func TestDuplicateOperationIDWithOtherParamsIsRejected(t *testing.T) {
	e := newApplyEnv(t)
	if code, out := replaceAndApply(t, e.root, "a.example", "--operation-id", clientOp); code != 0 {
		t.Fatal(out)
	}
	before, _ := os.ReadFile(paths.Paths{Root: e.root}.Mihomo())
	if code, out := run(t, e.root, "rules", "replace", "--file", ruleFile(t, `{"default":"direct","rules":[]}`), "--force", "--json"); code != 0 {
		t.Fatal(out)
	}
	os.Remove(e.sysLog)

	for _, args := range [][]string{{"apply", "--restart", "--operation-id", clientOp}, {"rollback", "--operation-id", clientOp, "whatever"}} {
		code, out := run(t, e.root, append(args, "--json")...)
		errObj := decodeError(t, out)
		if code == 0 || errObj["code"] != "operation_conflict" || errObj["operation_id"] != clientOp {
			t.Fatalf("%v: код %d: %s", args, code, out)
		}
	}
	if now, _ := os.ReadFile(paths.Paths{Root: e.root}.Mihomo()); string(now) != string(before) || systemctlCalls(t, e) != "" {
		t.Fatal("отклонённый повтор что-то изменил")
	}
	if code, out := run(t, e.root, "apply", "--operation-id", "op-bad", "--json"); code == 0 || decodeError(t, out)["code"] != "validation" {
		t.Fatalf("кривой ID: %s", out)
	}
}

// Откат apply: статус хранит rolled_back и ошибку без detail; повтор ID отдаёт ту же ошибку, а не новую попытку.
func TestRolledBackOperationKeepsItsError(t *testing.T) {
	e := newApplyEnv(t)
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	setSocksPort(t, e.root, freePort(t))

	code, out := run(t, e.root, "apply", "--operation-id", clientOp, "--json")

	if code == 0 || decodeError(t, out)["code"] != "reload_failed_rolled_back" || decodeError(t, out)["operation_id"] != clientOp {
		t.Fatalf("код %d: %s", code, out)
	}
	s := status(t, e.root, clientOp)
	if s.Operation.Phase != "rolled_back" || s.Operation.Error == nil || (*s.Operation.Error)["code"] != "reload_failed_rolled_back" {
		t.Fatalf("статус %+v", s.Operation)
	}
	if _, hasDetail := (*s.Operation.Error)["detail"]; hasDetail || len(s.Operation.Result) != 0 {
		t.Fatalf("в статусе detail или ответ откаченной операции: %+v", s.Operation)
	}
	os.Remove(e.sysLog)
	if code, out := run(t, e.root, "apply", "--operation-id", clientOp, "--json"); code == 0 || decodeError(t, out)["code"] != "reload_failed_rolled_back" || systemctlCalls(t, e) != "" {
		t.Fatalf("повтор откаченного ID: код %d, %s, %q", code, out, systemctlCalls(t, e))
	}
}

// Статус во время операции отвечает без блокировки и говорит, что она идёт.
func TestOperationStatusWhileRunning(t *testing.T) {
	e := newApplyEnv(t)
	if code, out := replaceAndApply(t, e.root, "a.example", "--operation-id", clientOp); code != 0 {
		t.Fatal(out)
	}
	p := paths.Paths{Root: e.root}
	// «Идёт»: фаза replaced, блокировку держим сами.
	dir := filepath.Join(p.Operations(), otherOp)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(dir, "journal.json"), `{"id":"`+otherOp+`","kind":"apply","phase":"replaced","started_at":"2026-12-28T13:01:00Z","updated_at":"2026-12-28T13:01:00Z"}`, 0o600)
	unlock, err := fsutil.Lock(context.Background(), filepath.Join(p.Etc(), ".lock"))
	if err != nil {
		t.Fatal(err)
	}
	s := status(t, e.root, otherOp)
	unlock()

	if s.Operation.Finished || s.Operation.Phase != "replaced" || !s.Running {
		t.Fatalf("статус %+v running=%v", s.Operation, s.Running)
	}
	if code, out := run(t, e.root, "operation", clientOp, "--json"); code != 0 || !strings.Contains(out, `"phase": "committed"`) {
		t.Fatalf("%s", out)
	}
	if code, out := run(t, e.root, "operation", "op-20261228T000000.000Z-000000000000", "--json"); code == 0 || decodeError(t, out)["code"] != "operation_not_found" {
		t.Fatalf("неизвестный ID: %s", out)
	}
}

// Reboot посреди операции клиента: статус виден без мутации, следующая мутация закрывает её,
// и повтор ID отдаёт итог, а не применяет заново.
func TestRebootClosesClientOperationAndReplayReturnsOutcome(t *testing.T) {
	e := newApplyEnv(t)
	p := paths.Paths{Root: e.root}
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	good, _ := os.ReadFile(p.Mihomo())

	// Убит в accepted (до любой мутации apply): rules.yaml мог смениться, runtime — нет.
	dir := filepath.Join(p.Operations(), clientOp)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	writeFile(t, filepath.Join(dir, "journal.json"), `{"id":"`+clientOp+`","kind":"apply","params":"restart=false","phase":"accepted","started_at":"2026-12-28T13:00:00Z","updated_at":"2026-12-28T13:00:00Z"}`, 0o600)
	if s := status(t, e.root, clientOp); s.Operation.Finished || s.Running {
		t.Fatalf("до reconcile: %+v", s)
	}
	os.Remove(e.sysLog)
	code, out := run(t, e.root, "rules", "replace", "--file", ruleFile(t, `{"default":"direct","rules":[]}`), "--force", "--json")
	if code != 0 || systemctlCalls(t, e) != "" {
		t.Fatalf("reconcile accepted: %s %q", out, systemctlCalls(t, e))
	}
	code, out = run(t, e.root, "apply", "--operation-id", clientOp, "--json")
	if code == 0 || decodeError(t, out)["code"] != "interrupted" || systemctlCalls(t, e) != "" {
		t.Fatalf("повтор прерванного ID: %s %q", out, systemctlCalls(t, e))
	}

	// Убит после замены конфига: reconcile возвращает снимок, статус — rolled_back с interrupted.
	crashedApply(t, e.root, apply.PhaseReplaced, good, withSocksPort(t, good, freePort(t)))
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	s := status(t, e.root, crashedID)
	if s.Operation.Phase != "rolled_back" || s.Operation.Error == nil || (*s.Operation.Error)["code"] != "interrupted" {
		t.Fatalf("после reconcile: %+v", s.Operation)
	}
	// После reconcile apply применяет желаемое состояние заново — уже своей операцией.
	if s := status(t, e.root, crashedID); s.Operation.Phase != "rolled_back" {
		t.Fatalf("после apply: %+v", s.Operation)
	}
	if code, out := run(t, e.root, "diff", "--json"); code != 0 || !strings.Contains(out, `"pending": false`) {
		t.Fatalf("diff: %s", out)
	}
}

// Часы клиента спешат: уборка старых операций идёт по времени сервера, свежая остаётся.
func TestPruneOrdersClientOperationsByServerTime(t *testing.T) {
	e := newApplyEnv(t)
	for i := 0; i < 20; i++ {
		if code, out := replaceAndApply(t, e.root, "d"+string(rune('a'+i))+".example"); code != 0 {
			t.Fatal(out)
		}
	}
	past := "op-20200101T000000.000Z-ffffffffffff"
	if code, out := replaceAndApply(t, e.root, "fresh.example", "--operation-id", past); code != 0 {
		t.Fatal(out)
	}
	if code, out := replaceAndApply(t, e.root, "last.example"); code != 0 {
		t.Fatal(out)
	}
	if code, out := run(t, e.root, "operation", past, "--json"); code != 0 {
		t.Fatalf("свежая операция клиента удалена из-за отставших часов: %s", out)
	}
}

func TestOperationStatusGolden(t *testing.T) {
	e := newApplyEnv(t)
	if code, out := replaceAndApply(t, e.root, "a.example", "--operation-id", clientOp); code != 0 {
		t.Fatal(out)
	}
	_, out := run(t, e.root, "operation", clientOp, "--json")
	goldenNorm(t, "operation", out)
}

// Старый сервер не знает features; новый называет operation_id — клиент включает ID по этому признаку.
func TestVersionAdvertisesOperationID(t *testing.T) {
	_, out := run(t, installedRoot(t), "version", "--json")
	if !strings.Contains(out, `"operation_id"`) {
		t.Fatalf("%s", out)
	}
}

func TestRunRequestReturnsRecoveryRequiredWhenFinishWriteFails(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root обходит права на каталог")
	}
	root := t.TempDir()
	ctx := &Context{Paths: paths.Paths{Root: root}}
	req := apply.Request{ID: clientOp, Kind: "apply", Params: "restart=false"}
	_, err := ctx.runRequest(req, func(tk *apply.Ticket) (any, error) {
		if tk == nil {
			t.Fatal("ticket не создан")
		}
		opDir := filepath.Join(ctx.Paths.Operations(), tk.ID())
		if err := os.Chmod(opDir, 0o500); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.Chmod(opDir, 0o700) })
		return map[string]any{"ok": true}, nil
	})
	e := apperr.From(err)
	if e.Code != apperr.RecoveryRequired || e.OperationID != clientOp {
		t.Fatalf("err = %+v", e)
	}
}

// status предупреждает о незакрытой операции: runtime_state описывает текущий процесс, а не желаемое состояние.
func TestStatusReportsRecoveryPending(t *testing.T) {
	e := installRole(t, "ingress")
	p := paths.Paths{Root: e.root}
	get := func() string {
		t.Helper()
		code, out := run(t, e.root, "status", "--json")
		if code != 0 {
			t.Fatalf("%d %s", code, out)
		}
		return out
	}
	if out := get(); strings.Contains(out, "recovery_") {
		t.Fatalf("без незакрытых операций полей быть не должно: %s", out)
	}
	dir := filepath.Join(p.Operations(), otherOp)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	get()
	if _, err := os.Stat(dir); err != nil {
		t.Fatalf("status удалил каталог начинающейся операции: %v", err)
	}
	journal := filepath.Join(dir, "journal.json")
	writeFile(t, journal, `{"id":"`+otherOp+`","kind":"apply","phase":"replaced"}`, 0o600)

	unlock, err := fsutil.Lock(context.Background(), filepath.Join(p.Etc(), ".lock"))
	if err != nil {
		t.Fatal(err)
	}
	running := get()
	unlock()
	if strings.Contains(running, "recovery_pending") {
		t.Fatalf("идущая операция показана как оборванная: %s", running)
	}
	if out := get(); !strings.Contains(out, `"recovery_pending": true`) {
		t.Fatal(out)
	}
	writeFile(t, journal, `{bad`, 0o600)
	if out := get(); !strings.Contains(out, "recovery_journal_error") || strings.Contains(out, "recovery_pending") {
		t.Fatal(out)
	}
}
