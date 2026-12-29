package cli

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/feerichnii/vps_manager/server/internal/fsutil"
	"github.com/feerichnii/vps_manager/server/internal/node"
	"github.com/feerichnii/vps_manager/server/internal/paths"
	"github.com/feerichnii/vps_manager/server/internal/readiness/readinesstest"
)

// fakeBin кладёт в начало PATH заглушку программы.
func fakeBin(t *testing.T, name, script string) {
	t.Helper()
	dir := t.TempDir()
	writeFile(t, filepath.Join(dir, name), "#!/bin/sh\n"+script+"\n", 0o755)
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
}

var normalizers = []struct {
	re   *regexp.Regexp
	repl string
}{
	{regexp.MustCompile(`sha256:[0-9a-f]{64}`), "sha256:<hex>"},
	{regexp.MustCompile(`op-\d{8}T\d{6}\.\d{3}Z-[0-9a-f]{12}`), "<operation-id>"},
	{regexp.MustCompile(`\d{8}T\d{6}\.\d{3}Z-[0-9a-f]{12}`), "<history-id>"},
	{regexp.MustCompile(`\d{4}-\d\d-\d\dT[\d:.]+Z`), "<time>"},
}

// goldenNorm — golden для ответов, где ревизии и время зависят от случайного порта и часов.
func goldenNorm(t *testing.T, name, got string) {
	t.Helper()
	for _, n := range normalizers {
		got = n.re.ReplaceAllString(got, n.repl)
	}
	golden(t, name, got)
}

type applyEnv struct {
	root     string
	sysLog   string
	listener net.Listener
	runtime  *readinesstest.Runtime
}

// systemctlShowActive — ответ заглушки systemctl на `show`: mihomo активен; в лог не пишется.
var systemctlShowActive = `if [ "$1" = show ]; then printf 'ActiveState=active\nMainPID=` + fmt.Sprint(readinesstest.MainPID) + `\n'; exit 0; fi
`

// newApplyEnv готовит корень с узлом, поддельными mihomo и systemctl и «работающим» mihomo:
// SOCKS5 на порту узла, владелец порта в поддельном /proc и controller с секретом из env.
func newApplyEnv(t *testing.T) *applyEnv {
	t.Helper()
	root := installedRoot(t)
	p := paths.Paths{Root: root}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	rt := readinesstest.Start(t, p.Proc(), ln, "test-controller-secret")
	rt.ConfigPath = p.Mihomo()

	n, err := node.Read(p.Node())
	if err != nil {
		t.Fatal(err)
	}
	n.SocksPort, n.ControllerPort = rt.SocksPort, rt.ControllerPort
	if err := node.Save(p.Node(), n); err != nil {
		t.Fatal(err)
	}
	writeFile(t, p.MihomoBin(), "#!/bin/sh\nexit 0\n", 0o755)
	sysLog := filepath.Join(t.TempDir(), "systemctl.log")
	fakeBin(t, "systemctl", systemctlShowActive+`echo "$@" >> `+sysLog+"\nexit 0")
	return &applyEnv{root: root, sysLog: sysLog, listener: ln, runtime: rt}
}

func TestApplyCommand(t *testing.T) {
	e := newApplyEnv(t)
	code, out := run(t, e.root, "apply", "--json")
	if code != 0 {
		t.Fatalf("код %d: %s", code, out)
	}
	goldenNorm(t, "apply", out)

	p := paths.Paths{Root: e.root}
	cfg, err := os.ReadFile(p.Mihomo())
	if err != nil || !strings.Contains(string(cfg), "# selfvpn-rules-revision: sha256:") {
		t.Fatalf("mihomo.yaml: %v\n%s", err, cfg)
	}
	log, _ := os.ReadFile(e.sysLog)
	if strings.TrimSpace(string(log)) != "restart selfvpn-mihomo.service" {
		t.Fatalf("systemctl: %q", log)
	}
	if fi, _ := os.Stat(p.Mihomo()); fi.Mode().Perm() != 0o640 {
		t.Fatalf("права mihomo.yaml %v", fi.Mode().Perm())
	}

	// после apply diff чист
	_, out = run(t, e.root, "diff", "--json")
	if !strings.Contains(out, `"pending": false`) {
		t.Fatalf("diff после apply: %s", out)
	}
}

func TestApplyNotInstalled(t *testing.T) {
	code, out := run(t, t.TempDir(), "apply", "--json")
	if code == 0 || decodeError(t, out)["code"] != "not_installed" {
		t.Fatalf("код %d: %s", code, out)
	}
	root := installedRoot(t) // нет mihomo
	code, out = run(t, root, "apply", "--json")
	if code == 0 || decodeError(t, out)["code"] != "not_installed" {
		t.Fatalf("без mihomo: код %d: %s", code, out)
	}
}

func TestApplyMihomoCheckFailed(t *testing.T) {
	e := newApplyEnv(t)
	p := paths.Paths{Root: e.root}
	writeFile(t, p.MihomoBin(), "#!/bin/sh\necho 'rule 3: unknown proxy' >&2\nexit 1\n", 0o755)
	code, out := run(t, e.root, "apply", "--json")
	if code == 0 {
		t.Fatal("ожидалась ошибка")
	}
	golden(t, "error_mihomo_check_failed", out)
	if _, err := os.Stat(p.Mihomo()); err == nil {
		t.Fatal("конфиг записан, хотя проверка не прошла")
	}
	if _, err := os.Stat(e.sysLog); err == nil {
		t.Fatal("systemctl вызван, хотя проверка не прошла")
	}
}

func TestApplyReloadFailedRolledBack(t *testing.T) {
	e := newApplyEnv(t)
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	good, _ := os.ReadFile(paths.Paths{Root: e.root}.Mihomo())

	// restart падает только пока в конфиге есть bad.example
	fakeBin(t, "systemctl", systemctlShowActive+`echo "$@" >> `+e.sysLog+"\n! grep -q bad.example "+paths.Paths{Root: e.root}.Mihomo())
	rev := revisionOf(t, e.root)
	body := `{"default":"direct","rules":[{"match":"domain","value":"bad.example","outbound":"direct"}]}`
	if code, out := run(t, e.root, "rules", "replace", "--file", ruleFile(t, body), "--if-revision", rev, "--json"); code != 0 {
		t.Fatal(out)
	}
	code, out := run(t, e.root, "apply", "--json")
	if code == 0 {
		t.Fatal("ожидалась ошибка")
	}
	if e := decodeError(t, out); e["code"] != "reload_failed_rolled_back" {
		t.Fatalf("%v", e)
	}
	if now, _ := os.ReadFile(paths.Paths{Root: e.root}.Mihomo()); string(now) != string(good) {
		t.Fatal("конфиг не вернулся")
	}
}

func TestApplyPortNotListeningFails(t *testing.T) {
	e := newApplyEnv(t)
	e.listener.Close()
	code, out := run(t, e.root, "apply", "--json")
	if code == 0 {
		t.Fatal("ожидалась ошибка: порт не слушается")
	}
	if c := decodeError(t, out)["code"]; c != "reload_failed_down" {
		t.Fatalf("код %v", c)
	}
}

func TestHistoryAndRollback(t *testing.T) {
	e := newApplyEnv(t)
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	_, hist := run(t, e.root, "history", "--json")
	var h struct {
		Entries []struct {
			ID      string
			Applied bool
			Rules   int
		}
	}
	if err := json.Unmarshal([]byte(hist), &h); err != nil || len(h.Entries) != 1 || !h.Entries[0].Applied || h.Entries[0].Rules != 2 {
		t.Fatalf("%v: %s", err, hist)
	}
	firstID := h.Entries[0].ID
	goldenNorm(t, "history", hist)

	// новый набор правил — и apply
	rev := revisionOf(t, e.root)
	body := `{"default":"direct","rules":[]}`
	run(t, e.root, "rules", "replace", "--file", ruleFile(t, body), "--if-revision", rev, "--json")
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	// разные секунды в ID: подождать нельзя, поэтому проверяем по ревизии
	_, hist = run(t, e.root, "history", "--json")
	if err := json.Unmarshal([]byte(hist), &h); err != nil || len(h.Entries) != 2 || !h.Entries[0].Applied || h.Entries[1].Applied {
		t.Fatalf("%v: %s", err, hist)
	}

	code, out := run(t, e.root, "rollback", firstID, "--json")
	if code != 0 {
		t.Fatalf("код %d: %s", code, out)
	}
	goldenNorm(t, "rollback", out)
	_, show := run(t, e.root, "rules", "show", "--json")
	if !strings.Contains(show, "203.0.113.0/24") {
		t.Fatalf("rollback не вернул правила:\n%s", show)
	}
}

func TestRollbackUnknownID(t *testing.T) {
	e := newApplyEnv(t)
	for _, id := range []string{"20260101T000000.000Z-aaaaaaaaaaaa", "../../etc/passwd"} {
		code, out := run(t, e.root, "rollback", id, "--json")
		if code == 0 || decodeError(t, out)["code"] != "validation" {
			t.Fatalf("%s: код %d: %s", id, code, out)
		}
	}
}

func TestRollbackRestoresRulesOnFailure(t *testing.T) {
	e := newApplyEnv(t)
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	_, hist := run(t, e.root, "history", "--json")
	var h struct{ Entries []struct{ ID string } }
	_ = json.Unmarshal([]byte(hist), &h)

	rev := revisionOf(t, e.root)
	run(t, e.root, "rules", "replace", "--file", ruleFile(t, `{"default":"direct","rules":[]}`), "--if-revision", rev, "--json")
	// второй набор применён: откат к первому — настоящее изменение, а не no-op (T11)
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	before, _ := os.ReadFile(paths.Paths{Root: e.root}.Rules())

	writeFile(t, paths.Paths{Root: e.root}.MihomoBin(), "#!/bin/sh\nexit 1\n", 0o755)
	if code, _ := run(t, e.root, "rollback", h.Entries[0].ID, "--json"); code == 0 {
		t.Fatal("ожидалась ошибка")
	}
	after, _ := os.ReadFile(paths.Paths{Root: e.root}.Rules())
	if string(before) != string(after) {
		t.Fatal("rules.yaml не восстановлен после неудачного rollback")
	}
}

// assertRuntimeUntouched: ни mihomo.yaml, ни systemctl не тронуты.
func assertRuntimeUntouched(t *testing.T, e *applyEnv, wantCfg string) {
	t.Helper()
	p := paths.Paths{Root: e.root}
	cfg, err := os.ReadFile(p.Mihomo())
	if wantCfg == "" && err == nil || wantCfg != "" && string(cfg) != wantCfg {
		t.Fatalf("mihomo.yaml изменён: %v\n%s", err, cfg)
	}
	if _, err := os.Stat(e.sysLog); err == nil {
		t.Fatal("systemctl вызван")
	}
}

func TestApplyEnvProblemsChangeNothing(t *testing.T) {
	cases := []struct {
		name, env, code string
	}{
		{"malformed", "MIHOMO_SECRET=s\nhttp://user:hunter2@proxy\n", "validation"},
		{"missing", "", "not_installed"},
		{"no controller secret", "# пусто\n", "validation"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			e := newApplyEnv(t)
			p := paths.Paths{Root: e.root}
			if c.env == "" {
				os.Remove(p.Env())
			} else {
				writeFile(t, p.Env(), c.env, 0o640)
			}
			t.Setenv("MIHOMO_SECRET", "from-process-env")

			code, out := run(t, e.root, "apply", "--json")

			if code == 0 || decodeError(t, out)["code"] != c.code {
				t.Fatalf("код %d: %s", code, out)
			}
			if strings.Contains(out, "hunter2") {
				t.Fatalf("ответ раскрывает содержимое env: %s", out)
			}
			assertRuntimeUntouched(t, e, "")
		})
	}
}

func TestApplyUnreadableConfigChangesNothing(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("тест на EACCES невалиден под root")
	}
	e := newApplyEnv(t)
	p := paths.Paths{Root: e.root}
	writeFile(t, p.Mihomo(), "old: config\n", 0o000)
	t.Cleanup(func() { os.Chmod(p.Mihomo(), 0o640) })

	code, out := run(t, e.root, "apply", "--json")

	if code == 0 || decodeError(t, out)["code"] != "permission" {
		t.Fatalf("код %d: %s", code, out)
	}
	os.Chmod(p.Mihomo(), 0o640)
	assertRuntimeUntouched(t, e, "old: config\n")
}

func TestRollbackRestoreFailureIsRecoveryRequired(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("тест на отказ восстановления прав невалиден под root")
	}
	e := newApplyEnv(t)
	p := paths.Paths{Root: e.root}
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	_, hist := run(t, e.root, "history", "--json")
	var h struct{ Entries []struct{ ID string } }
	_ = json.Unmarshal([]byte(hist), &h)
	rev := revisionOf(t, e.root)
	run(t, e.root, "rules", "replace", "--file", ruleFile(t, `{"default":"direct","rules":[]}`), "--if-revision", rev, "--json")
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}

	// mihomo -t падает: rollback завершается до изменения runtime и rules.yaml.
	writeFile(t, p.MihomoBin(), "#!/bin/sh\nchmod 500 "+p.Etc()+"\nexit 1\n", 0o755)
	t.Cleanup(func() { os.Chmod(p.Etc(), 0o750) })
	beforeRules, _ := os.ReadFile(p.Rules())

	code, out := run(t, e.root, "rollback", h.Entries[0].ID, "--json")

	if code == 0 {
		t.Fatal("ожидалась ошибка")
	}
	errObj := decodeError(t, out)
	if errObj["code"] != "mihomo_check_failed" {
		t.Fatalf("%v", errObj)
	}
	afterRules, _ := os.ReadFile(p.Rules())
	if string(afterRules) != string(beforeRules) {
		t.Fatal("rules.yaml изменился при провале mihomo -t")
	}
}

func TestMutationsWithBusyLockAreBusyAndChangeNothing(t *testing.T) {
	e := newApplyEnv(t)
	p := paths.Paths{Root: e.root}
	unlock, err := fsutil.Lock(context.Background(), filepath.Join(p.Etc(), ".lock"))
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	rulesBefore, _ := os.ReadFile(p.Rules())

	for _, args := range [][]string{
		{"apply"},
		{"rules", "replace", "--file", ruleFile(t, `{"default":"direct","rules":[]}`), "--force"},
		{"secret", "unset", "--name", "PROXY_URL"},
	} {
		start := time.Now()
		code, out := run(t, e.root, append(args, "--json")...)

		if code == 0 || decodeError(t, out)["code"] != "busy" {
			t.Fatalf("%v: код %d: %s", args, code, out)
		}
		if took := time.Since(start); took > 3*time.Second {
			t.Fatalf("%v: ждали %v", args, took)
		}
	}
	if now, _ := os.ReadFile(p.Rules()); string(now) != string(rulesBefore) {
		t.Fatal("rules.yaml изменён при занятой блокировке")
	}
	assertRuntimeUntouched(t, e, "")
}

func TestIgnoreHangupSurvivesSessionLoss(t *testing.T) {
	IgnoreHangup()

	if err := syscall.Kill(os.Getpid(), syscall.SIGHUP); err != nil {
		t.Fatal(err)
	}
	time.Sleep(50 * time.Millisecond)
	// процесс жив — тест дошёл до конца
}

func TestSecretSetMalformedEnvKeepsFile(t *testing.T) {
	root := installedRoot(t)
	p := paths.Paths{Root: root}
	bad := "MIHOMO_SECRET=s\ngarbage line\n"
	writeFile(t, p.Env(), bad, 0o640)
	value := filepath.Join(t.TempDir(), "v")
	writeFile(t, value, "http://u:p@proxy.example:8080", 0o600)

	code, out := run(t, root, "secret", "set", "--name", "PROXY_URL", "--file", value, "--json")

	if code == 0 || decodeError(t, out)["code"] != "validation" {
		t.Fatalf("код %d: %s", code, out)
	}
	if got, _ := os.ReadFile(p.Env()); string(got) != bad {
		t.Fatalf("env переписан: %q", got)
	}
}
