package cli

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/feerichnii/vps_manager/server/internal/apply"
	"github.com/feerichnii/vps_manager/server/internal/fsutil"
	"github.com/feerichnii/vps_manager/server/internal/node"
	"github.com/feerichnii/vps_manager/server/internal/paths"
	"github.com/feerichnii/vps_manager/server/internal/readiness/readinesstest"
	"github.com/feerichnii/vps_manager/server/internal/rules"
)

type installEnv struct {
	root  string
	state string
	port  int
}

var installController struct {
	once   sync.Once
	start  error
	mu     sync.RWMutex
	socks  int
	config string
}

func ensureInstallController(t *testing.T, socksPort int, configPath string) {
	t.Helper()
	installController.once.Do(func() {
		ln, err := net.Listen("tcp", "127.0.0.1:9090")
		if err != nil {
			installController.start = err
			return
		}
		go func() {
			_ = http.Serve(ln, http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
				installController.mu.RLock()
				socks, config := installController.socks, installController.config
				installController.mu.RUnlock()
				switch req.URL.Path {
				case "/configs":
					fmt.Fprintf(w, `{"port":0,"socks-port":%d,"mixed-port":0}`, socks)
				default:
					if !readinesstest.ServeLoadedSet(w, req, config) {
						http.NotFound(w, req)
					}
				}
			}))
		}()
	})
	if installController.start != nil {
		t.Fatal(installController.start)
	}
	installController.mu.Lock()
	installController.socks, installController.config = socksPort, configPath
	installController.mu.Unlock()
}

// newInstallEnv: пустой корень, заглушки systemctl/id/useradd/userdel и слушающий порт.
func newInstallEnv(t *testing.T) *installEnv {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	state := t.TempDir()
	root := t.TempDir()
	p := paths.Paths{Root: root}
	readinesstest.Start(t, p.Proc(), ln, "test-controller-secret").ConfigPath = p.Mihomo()
	ensureInstallController(t, ln.Addr().(*net.TCPAddr).Port, p.Mihomo())
	fakeBin(t, "systemctl", fmt.Sprintf(`S=%s
for a; do U=$a; done
if [ "$1" = show ]; then
  if [ -f $S/active.$U ]; then printf 'ActiveState=active\nMainPID=%d\n'; else printf 'ActiveState=inactive\nMainPID=0\n'; fi
  exit 0
fi
echo "$@" >> $S/log
case "$1" in
  is-enabled) if [ -f $S/fail.is-enabled ]; then echo "Failed to connect to bus" >&2; exit 1; fi; if [ -f $S/real-systemd ] && [ ! -f %s ]; then echo not-found; exit 4; fi; if [ -f $S/enabled.$U ]; then echo enabled; exit 0; else echo disabled; exit 1; fi;;
  is-active) if [ -f $S/active.$U ]; then echo active; exit 0; else echo inactive; exit 3; fi;;
  enable) if [ -f $S/fail.enable ]; then exit 1; fi; touch $S/enabled.$U; case "$*" in *--now*) touch $S/active.$U;; esac;;
  disable) if [ -f $S/real-systemd ] && [ ! -f %s ]; then echo "Unit file does not exist" >&2; exit 1; fi; rm -f $S/enabled.$U $S/active.$U;;
  stop) rm -f $S/active.$U;;
  restart) if [ -f $S/fail.restart ]; then exit 1; fi; touch $S/active.$U;;
esac
exit 0`, state, readinesstest.MainPID, filepath.Join(p.Systemd(), paths.MihomoUnit), filepath.Join(p.Systemd(), paths.MihomoUnit)))
	fakeBin(t, "id", fmt.Sprintf(`[ -f %s/user.$2 ]`, state))
	fakeBin(t, "useradd", fmt.Sprintf(`for a; do U=$a; done; echo "$@" >> %s/useradd; touch %s/user.$U`, state, state))
	fakeBin(t, "usermod", fmt.Sprintf(`echo "$@" >> %s/usermod`, state))
	fakeBin(t, "userdel", fmt.Sprintf(`rm -f %s/user.$1`, state))
	fakeBin(t, "pkill", fmt.Sprintf(`echo "$@" >> %s/pkill`, state))
	fakeBin(t, "journalctl", `echo "fake journal"`)
	return &installEnv{root: root, state: state, port: ln.Addr().(*net.TCPAddr).Port}
}

func (e *installEnv) logLines(t *testing.T) []string {
	t.Helper()
	b, _ := os.ReadFile(filepath.Join(e.state, "log"))
	s := strings.TrimSpace(string(b))
	if s == "" {
		return nil
	}
	return strings.Split(s, "\n")
}

// makeRelease собирает каталог релиза с заглушками rulesd и mihomo.
func makeRelease(t *testing.T, api int, mihomoVer string, checkOK bool) string {
	t.Helper()
	dir := t.TempDir()
	writeFile(t, filepath.Join(dir, "rulesd"),
		fmt.Sprintf("#!/bin/sh\necho '{\"api\":%d,\"rulesd\":\"0.3.0\",\"mihomo\":\"\",\"installed\":false,\"role\":\"\"}'\n", api), 0o755)
	check := "exit 0"
	if !checkOK {
		check = "echo 'bad config' >&2; exit 1"
	}
	writeFile(t, filepath.Join(dir, "mihomo"),
		fmt.Sprintf("#!/bin/sh\ncase \"$1\" in\n  -v) echo 'Mihomo Meta %s linux amd64'; exit 0;;\n  -t) %s;;\nesac\nexit 0\n", mihomoVer, check), 0o755)
	return dir
}

func countLines(lines []string, prefix string) int {
	n := 0
	for _, l := range lines {
		if strings.HasPrefix(l, prefix) {
			n++
		}
	}
	return n
}

func TestInstallIngress(t *testing.T) {
	e := newInstallEnv(t)
	rel := makeRelease(t, 1, "v1.19.2", true)
	code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", rel, "--socks-port", fmt.Sprint(e.port))
	if code != 0 {
		t.Fatalf("код %d: %s", code, out)
	}
	golden(t, "install_ingress", out)

	p := paths.Paths{Root: e.root}
	for _, f := range []string{p.Node(), p.Rules(), p.Env(), p.Mihomo(), p.MihomoBin(),
		filepath.Join(p.Systemd(), "selfvpn-mihomo.service"), filepath.Join(p.Systemd(), "selfvpn-link@.service")} {
		if _, err := os.Stat(f); err != nil {
			t.Errorf("нет %s: %v", f, err)
		}
	}
	env, _ := os.ReadFile(p.Env())
	if !regexp.MustCompile(`(?m)^MIHOMO_SECRET=[0-9a-f]{64}$`).Match(env) {
		t.Errorf("env: %q", env)
	}
	if fi, _ := os.Stat(p.Env()); fi.Mode().Perm() != 0o640 {
		t.Errorf("права env %v", fi.Mode().Perm())
	}
	if fi, _ := os.Stat(p.Etc()); fi.Mode().Perm() != 0o750 {
		t.Errorf("права etc %v", fi.Mode().Perm())
	}
	if fi, _ := os.Stat(p.SSHDir()); fi.Mode().Perm() != 0o700 {
		t.Errorf("права .ssh %v", fi.Mode().Perm())
	}
	if tgt, _ := os.Readlink(p.BinLink()); tgt != filepath.Join(p.Current(), "rulesd") {
		t.Errorf("ссылка rulesd: %q", tgt)
	}
	ua, _ := os.ReadFile(filepath.Join(e.state, "useradd"))
	if !strings.Contains(string(ua), "--system") || !strings.Contains(string(ua), "/usr/sbin/nologin") {
		t.Errorf("useradd: %q", ua)
	}

	lines := e.logLines(t)
	want := []string{"daemon-reload", "restart selfvpn-mihomo.service", "enable --now selfvpn-mihomo.service"}
	for _, w := range want {
		found := false
		for _, l := range lines {
			found = found || l == w
		}
		if !found {
			t.Errorf("systemctl %q не вызывался: %v", w, lines)
		}
	}

	// установленный узел виден через version и doctor
	_, v := run(t, e.root, "version", "--json")
	if !strings.Contains(v, `"installed": true`) || !strings.Contains(v, `"role": "ingress"`) || !strings.Contains(v, "v1.19.2") {
		t.Errorf("version: %s", v)
	}
}

func TestInstallIsIdempotent(t *testing.T) {
	e := newInstallEnv(t)
	rel := makeRelease(t, 1, "v1.19.2", true)
	args := []string{"install", "--role", "ingress", "--release-dir", rel, "--socks-port", fmt.Sprint(e.port)}
	if code, out := run(t, e.root, args...); code != 0 {
		t.Fatal(out)
	}
	before := e.logLines(t)
	code, out := run(t, e.root, args...)
	if code != 0 {
		t.Fatal(out)
	}
	golden(t, "install_again", out)
	after := e.logLines(t)
	if countLines(after, "restart") != countLines(before, "restart") || countLines(after, "daemon-reload") != countLines(before, "daemon-reload") {
		t.Fatalf("повторная установка перезапустила службу:\nбыло %v\nстало %v", before, after)
	}
}

func TestInstallUpgradeSwitchesRelease(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	port := fmt.Sprint(e.port)
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", makeRelease(t, 1, "v1.19.2", true), "--socks-port", port); code != 0 {
		t.Fatal(out)
	}
	first, _ := os.Readlink(p.Current())
	code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", makeRelease(t, 1, "v1.19.3", true))
	if code != 0 {
		t.Fatal(out)
	}
	second, _ := os.Readlink(p.Current())
	if first == second || !strings.HasSuffix(second, "0.3.0_v1.19.3") {
		t.Fatalf("current: %q -> %q", first, second)
	}
	if countLines(e.logLines(t), "restart") != 2 {
		t.Fatalf("ожидался перезапуск при обновлении: %v", e.logLines(t))
	}
	// узел и ключи не тронуты
	if _, err := os.Stat(p.Node()); err != nil {
		t.Fatal(err)
	}
}

func TestInstallReadsNodeUnderLock(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", makeRelease(t, 1, "v1.19.2", true), "--socks-port", fmt.Sprint(e.port)); code != 0 {
		t.Fatal(out)
	}
	unlock, err := fsutil.Lock(context.Background(), filepath.Join(p.Etc(), ".lock"))
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()

	type result struct {
		code int
		out  string
	}
	done := make(chan result, 1)
	go func() {
		code, out := runWithEnv(t, e.root, Env{Version: "0.3.0", Geteuid: func() int { return 0 }, LockWait: 2 * time.Second},
			"install", "--role", "ingress", "--release-dir", makeRelease(t, 1, "v1.19.2", true))
		done <- result{code: code, out: out}
	}()

	time.Sleep(120 * time.Millisecond)
	n := node.FromLegacy(rules.RoleEgress, e.port, "")
	if err := node.Save(p.Node(), n); err != nil {
		t.Fatal(err)
	}
	unlock()

	got := <-done
	if got.code == 0 {
		t.Fatalf("ожидалась ошибка: %s", got.out)
	}
	errBody := decodeError(t, got.out)
	if errBody["code"] != "validation" || !strings.Contains(errBody["message"].(string), "узел уже установлен с ролью egress") {
		t.Fatalf("ожидался отказ по новой роли под lock: code=%v out=%s", errBody["code"], got.out)
	}
}

func TestInstallFailedApplyRestoresPreviousRelease(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	port := fmt.Sprint(e.port)
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", makeRelease(t, 1, "v1.19.2", true), "--socks-port", port); code != 0 {
		t.Fatal(out)
	}
	first, _ := os.Readlink(p.Current())
	code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", makeRelease(t, 1, "v1.19.3", false))
	if code == 0 {
		t.Fatal("ожидалась ошибка")
	}
	if c := decodeError(t, out)["code"]; c != "mihomo_check_failed" {
		t.Fatalf("код %v", c)
	}
	if now, _ := os.Readlink(p.Current()); now != first {
		t.Fatalf("current не вернулся: %q, было %q", now, first)
	}
}

func TestInstallFailedApplyRestoresInstallSnapshot(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	writeFile(t, filepath.Join(e.state, "fail.restart"), "1\n", 0o644)

	code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", makeRelease(t, 1, "v1.19.2", true), "--socks-port", fmt.Sprint(e.port))
	if code == 0 {
		t.Fatal("ожидалась ошибка")
	}
	if c := decodeError(t, out)["code"]; c != "reload_failed_rolled_back" {
		t.Fatalf("код %v", c)
	}
	for _, path := range []string{p.Env(), p.Node(), p.Rules(), p.Current(), p.BinLink()} {
		if _, err := os.Lstat(path); !os.IsNotExist(err) {
			t.Fatalf("%s должен быть откатан: err=%v", path, err)
		}
	}
}

func TestInstallEgress(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	code, out := run(t, e.root, "install", "--role", "egress", "--release-dir", makeRelease(t, 1, "v1.19.2", true), "--socks-port", fmt.Sprint(e.port))
	if code != 0 {
		t.Fatalf("код %d: %s", code, out)
	}
	if _, err := os.Stat(filepath.Join(p.Systemd(), "selfvpn-link@.service")); err == nil {
		t.Error("на egress не нужен юнит ссылок")
	}
	if _, err := os.Stat(p.SSHDir()); err == nil {
		t.Error("на egress не нужен .ssh")
	}
	n, _ := os.ReadFile(p.Node())
	if !strings.Contains(string(n), "PROXY_URL") || !strings.Contains(string(n), "role: egress") {
		t.Errorf("node.yaml:\n%s", n)
	}
}

func TestInstallRejects(t *testing.T) {
	e := newInstallEnv(t)
	good := makeRelease(t, 1, "v1.19.2", true)
	port := fmt.Sprint(e.port)
	cases := []struct {
		name string
		args []string
		code string
	}{
		{"api", []string{"--role", "ingress", "--release-dir", makeRelease(t, 7, "v1.19.2", true)}, "api_mismatch"},
		{"пустой каталог", []string{"--role", "ingress", "--release-dir", t.TempDir()}, "validation"},
		{"нет каталога", []string{"--role", "ingress", "--release-dir", "/nonexistent"}, "validation"},
		{"роль", []string{"--role", "middle", "--release-dir", good}, "validation"},
	}
	for _, c := range cases {
		code, out := run(t, e.root, append([]string{"install"}, c.args...)...)
		if code == 0 || decodeError(t, out)["code"] != c.code {
			t.Errorf("%s: код %d: %s", c.name, code, out)
		}
	}
	if _, err := os.Stat(filepath.Join(e.root, "etc")); err == nil {
		t.Error("отказ не должен ничего создавать")
	}
	// смена роли у установленного узла
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", good, "--socks-port", port); code != 0 {
		t.Fatal(out)
	}
	code, out := run(t, e.root, "install", "--role", "egress", "--release-dir", good)
	if code == 0 || decodeError(t, out)["code"] != "validation" {
		t.Errorf("смена роли: код %d: %s", code, out)
	}
	// usage
	if code, _ := run(t, e.root, "install"); code != 2 {
		t.Errorf("без флагов код %d, ожидался 2", code)
	}
}

func TestInstallKeepsExistingEnvSecret(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	writeFile(t, p.Env(), "PROXY_URL=http://u:p@example.org:8080\nMIHOMO_SECRET=abc\n", 0o600)
	rel := makeRelease(t, 1, "v1.19.2", true)
	if code, out := run(t, e.root, "install", "--role", "egress", "--release-dir", rel, "--socks-port", fmt.Sprint(e.port)); code != 0 {
		t.Fatal(out)
	}
	env, _ := os.ReadFile(p.Env())
	if !strings.Contains(string(env), "MIHOMO_SECRET=abc\n") || strings.Count(string(env), "MIHOMO_SECRET") != 1 || !strings.Contains(string(env), "PROXY_URL=") {
		t.Fatalf("env изменён: %q", env)
	}
}

func TestUninstallAndPurge(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	rel := makeRelease(t, 1, "v1.19.2", true)
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", rel, "--socks-port", fmt.Sprint(e.port)); code != 0 {
		t.Fatal(out)
	}
	writeFile(t, filepath.Join(p.Links(), "egress1.env"), "LINK_HOST=203.0.113.5\n", 0o640)
	writeFile(t, filepath.Join(e.state, "enabled.selfvpn-link@egress1.service"), "", 0o644)

	code, out := run(t, e.root, "uninstall")
	if code != 0 {
		t.Fatal(out)
	}
	golden(t, "uninstall", out)
	for _, f := range []string{p.Lib(), filepath.Join(p.Systemd(), "selfvpn-mihomo.service"), filepath.Join(p.Systemd(), "selfvpn-link@.service")} {
		if _, err := os.Lstat(f); err == nil {
			t.Errorf("%s не удалён", f)
		}
	}
	if _, err := os.Lstat(p.BinLink()); err == nil {
		t.Error("ссылка rulesd осталась")
	}
	for _, f := range []string{p.Node(), p.Rules(), p.Env()} {
		if _, err := os.Stat(f); err != nil {
			t.Errorf("без --purge должен остаться %s", f)
		}
	}
	lines := e.logLines(t)
	if countLines(lines, "disable --now selfvpn-mihomo.service") != 1 || countLines(lines, "disable --now selfvpn-link@egress1.service") != 1 {
		t.Errorf("systemctl: %v", lines)
	}

	// повторный запуск ничего не меняет
	code, out = run(t, e.root, "uninstall")
	if code != 0 || !strings.Contains(out, `"changed": false`) {
		t.Fatalf("повторный uninstall: %d %s", code, out)
	}

	code, out = run(t, e.root, "uninstall", "--purge")
	if code != 0 || !strings.Contains(out, `"purged": true`) {
		t.Fatal(out)
	}
	if _, err := os.Stat(p.Etc()); err == nil {
		t.Error("--purge не удалил /etc/selfvpn")
	}
}

func TestDoctorAfterInstall(t *testing.T) {
	e := newInstallEnv(t)
	rel := makeRelease(t, 1, "v1.19.2", true)
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", rel, "--socks-port", fmt.Sprint(e.port)); code != 0 {
		t.Fatal(out)
	}
	_, out := run(t, e.root, "doctor")
	if !strings.Contains(out, `"ok": true`) || !strings.Contains(out, "служба selfvpn-mihomo.service") {
		t.Fatalf("doctor:\n%s", out)
	}
	os.Remove(filepath.Join(e.state, "active.selfvpn-mihomo.service"))
	_, out = run(t, e.root, "doctor")
	if !strings.Contains(out, `"ok": false`) {
		t.Fatalf("служба остановлена, а doctor ok:\n%s", out)
	}
}

// F02: та же версия с другими байтами не перезаписывает установленный релиз.
func TestInstallSameVersionDifferentBytesGetsOwnReleaseDir(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	first := makeRelease(t, 1, "v1.19.2", true)
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", first, "--socks-port", fmt.Sprint(e.port)); code != 0 {
		t.Fatal(out)
	}
	firstDir, _ := os.Readlink(p.Current())
	firstBytes, _ := os.ReadFile(filepath.Join(firstDir, "mihomo"))

	second := makeRelease(t, 1, "v1.19.2", true)
	writeFile(t, filepath.Join(second, "mihomo"), "#!/bin/sh\n# other build\necho v1.19.2\n", 0o755)
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", second); code != 0 {
		t.Fatal(out)
	}
	secondDir, _ := os.Readlink(p.Current())
	if secondDir == firstDir {
		t.Fatalf("current остался на %s: прежний релиз перезаписан", firstDir)
	}
	if now, _ := os.ReadFile(filepath.Join(firstDir, "mihomo")); string(now) != string(firstBytes) {
		t.Fatal("байты прежнего релиза изменены")
	}
}

// F02: отказ enable после успешного apply возвращает службу в прежнее состояние (не работала — остановлена).
func TestInstallEnableFailureRestoresRuntimeState(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	writeFile(t, filepath.Join(e.state, "fail.enable"), "1\n", 0o644)
	// Как настоящий systemd: отсутствующий юнит — not-found, выключить его нельзя.
	writeFile(t, filepath.Join(e.state, "real-systemd"), "1\n", 0o644)
	code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", makeRelease(t, 1, "v1.19.2", true), "--socks-port", fmt.Sprint(e.port))
	if code == 0 {
		t.Fatal("ожидалась ошибка")
	}
	if c := decodeError(t, out)["code"]; c != "internal" {
		t.Fatalf("код %v: %s", c, out)
	}
	if _, err := os.Stat(filepath.Join(e.state, "active."+paths.MihomoUnit)); err == nil {
		t.Fatal("служба оставлена запущенной, хотя до install не работала")
	}
	for _, path := range []string{p.Node(), p.Current(), p.Mihomo()} {
		if _, err := os.Lstat(path); !os.IsNotExist(err) {
			t.Fatalf("%s должен быть откатан", path)
		}
	}
}

func TestCaptureFileRecordsOwner(t *testing.T) {
	path := filepath.Join(t.TempDir(), "f")
	writeFile(t, path, "x", 0o640)
	sf, err := captureFile(path)
	if err != nil || !sf.hasOwner || sf.uid != os.Getuid() {
		t.Fatalf("%+v %v", sf, err)
	}
}

// Обрыв install (kill/перезагрузка) посреди мутаций: журнал на диске, следующая изменяющая команда
// возвращает файлы, ссылку current и службу, затем закрывает журнал.
func TestInterruptedInstallIsRolledBackByNextCommand(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	rel := makeRelease(t, 1, "v1.19.2", true)
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", rel, "--socks-port", fmt.Sprint(e.port)); code != 0 {
		t.Fatal(out)
	}
	if _, err := os.Stat(filepath.Join(p.Etc(), "install-journal.json")); err == nil {
		t.Fatal("после успешного install журнал должен быть закрыт")
	}
	nodeBefore, _ := os.ReadFile(p.Node())
	currentBefore, _ := os.Readlink(p.Current())

	// Снимок «до обновления» на диске, затем имитируем, что обновление успело подменить файлы и ссылку
	// и умерло, не дойдя до commit.
	ctx := &Context{Paths: p}
	snap, err := captureInstallSnapshot(&installFlags{role: rules.RoleIngress}, p)
	if err != nil {
		t.Fatal(err)
	}
	if err := ctx.writeInstallJournal(snap, rules.RoleIngress); err != nil {
		t.Fatal(err)
	}
	writeFile(t, p.Node(), string(nodeBefore)+"# half-written upgrade\n", 0o640)
	bogus := filepath.Join(p.Releases(), "v9.9.9-broken")
	if err := os.MkdirAll(bogus, 0o755); err != nil {
		t.Fatal(err)
	}
	_ = os.Remove(p.Current())
	if err := os.Symlink(bogus, p.Current()); err != nil {
		t.Fatal(err)
	}

	code, out := run(t, e.root, "status", "--json")
	if code != 0 || !strings.Contains(out, `"install_pending": true`) {
		t.Fatalf("status должен предупреждать о прерванном install: %d %s", code, out)
	}

	// Любая изменяющая команда: здесь apply.
	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	if nodeAfter, _ := os.ReadFile(p.Node()); string(nodeAfter) != string(nodeBefore) {
		t.Fatalf("node.yaml не возвращён: %q", nodeAfter)
	}
	if cur, _ := os.Readlink(p.Current()); cur != currentBefore {
		t.Fatalf("current = %s, ожидался %s", cur, currentBefore)
	}
	if _, err := os.Stat(filepath.Join(p.Etc(), "install-journal.json")); err == nil {
		t.Fatal("журнал не закрыт после восстановления")
	}
	if _, out := run(t, e.root, "status", "--json"); strings.Contains(out, "install_pending") {
		t.Fatalf("после восстановления предупреждения быть не должно: %s", out)
	}
}

// Неудачный install закрывает журнал сам: следующая команда не откатывает ничего повторно.
func TestFailedInstallClosesItsJournal(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	writeFile(t, filepath.Join(e.state, "fail.enable"), "1\n", 0o644)
	if code, _ := run(t, e.root, "install", "--role", "ingress", "--release-dir", makeRelease(t, 1, "v1.19.2", true), "--socks-port", fmt.Sprint(e.port)); code == 0 {
		t.Fatal("ожидалась ошибка")
	}
	if _, err := os.Stat(filepath.Join(p.Etc(), "install-journal.json")); err == nil {
		t.Fatal("журнал должен быть закрыт после завершённого отката")
	}
}

func TestInstallJournalRoundTrip(t *testing.T) {
	root := t.TempDir()
	p := paths.Paths{Root: root}
	if err := os.MkdirAll(p.Etc(), 0o755); err != nil {
		t.Fatal(err)
	}
	writeFile(t, p.Node(), "role: ingress\n", 0o640)
	snap, err := captureInstallSnapshot(&installFlags{role: rules.RoleEgress}, p)
	if err != nil {
		t.Fatal(err)
	}
	ctx := &Context{Paths: p}
	if err := ctx.writeInstallJournal(snap, rules.RoleEgress); err != nil {
		t.Fatal(err)
	}
	j, err := ctx.readInstallJournal()
	if err != nil || j == nil || j.Role != rules.RoleEgress {
		t.Fatalf("%+v %v", j, err)
	}
	back := j.snapshot()
	if len(back.files) != len(snap.files) || len(back.links) != len(snap.links) {
		t.Fatalf("снимок не совпал: %d/%d файлов, %d/%d ссылок", len(back.files), len(snap.files), len(back.links), len(snap.links))
	}
	for i := range snap.files {
		if back.files[i].path != snap.files[i].path || string(back.files[i].data) != string(snap.files[i].data) ||
			back.files[i].exists != snap.files[i].exists || back.files[i].mode != snap.files[i].mode {
			t.Fatalf("файл %d: %+v != %+v", i, back.files[i], snap.files[i])
		}
	}
	if err := ctx.closeInstallJournal(); err != nil {
		t.Fatal(err)
	}
	if j, _ := ctx.readInstallJournal(); j != nil {
		t.Fatal("журнал не удалён")
	}
}

// Отказ проверки до записи журнала не оставляет install_pending: роль не совпала, файлы не менялись.
func TestRejectedInstallLeavesNoJournal(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	rel := makeRelease(t, 1, "v1.19.2", true)
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", rel, "--socks-port", fmt.Sprint(e.port)); code != 0 {
		t.Fatal(out)
	}
	if code, _ := run(t, e.root, "install", "--role", "egress", "--release-dir", rel); code == 0 {
		t.Fatal("ожидался отказ смены роли")
	}
	if _, err := os.Stat(filepath.Join(p.Etc(), "install-journal.json")); err == nil {
		t.Fatal("отказ проверки оставил журнал install")
	}
}

// Пока install держит блокировку, журнал на диске — это идущая установка, а не обрыв.
func TestStatusHidesInstallJournalWhileLocked(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", makeRelease(t, 1, "v1.19.2", true), "--socks-port", fmt.Sprint(e.port)); code != 0 {
		t.Fatal(out)
	}
	ctx := &Context{Paths: p}
	snap, err := captureInstallSnapshot(&installFlags{role: rules.RoleIngress}, p)
	if err != nil {
		t.Fatal(err)
	}
	if err := ctx.writeInstallJournal(snap, rules.RoleIngress); err != nil {
		t.Fatal(err)
	}
	unlock, err := fsutil.Lock(context.Background(), filepath.Join(p.Etc(), ".lock"))
	if err != nil {
		t.Fatal(err)
	}
	code, running := run(t, e.root, "status", "--json")
	unlock()
	if code != 0 || strings.Contains(running, "install_pending") {
		t.Fatalf("идущий install показан как оборванный: %d %s", code, running)
	}
	if _, out := run(t, e.root, "status", "--json"); !strings.Contains(out, `"install_pending": true`) {
		t.Fatalf("после освобождения блокировки нужен install_pending: %s", out)
	}
}

// Чужая версия журнала не восстанавливается и файлы не трогает.
func TestUnknownInstallJournalIsNotApplied(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", makeRelease(t, 1, "v1.19.2", true), "--socks-port", fmt.Sprint(e.port)); code != 0 {
		t.Fatal(out)
	}
	before, _ := os.ReadFile(p.Node())
	writeFile(t, filepath.Join(p.Etc(), "install-journal.json"), `{"version":2,"role":"ingress"}`+"\n", 0o600)
	code, out := run(t, e.root, "apply", "--json")
	if code == 0 || !strings.Contains(out, "recovery_required") {
		t.Fatalf("ожидался recovery_required: %d %s", code, out)
	}
	if after, _ := os.ReadFile(p.Node()); string(after) != string(before) {
		t.Fatal("непринятый журнал изменил node.yaml")
	}
}

// Install оборвался после restart apply: откат возвращает прежний конфиг, а операцию нельзя
// зафиксировать только потому, что возвращённый узел снова готов.
func TestInterruptedInstallRollsBackApplyInsteadOfCommitting(t *testing.T) {
	e := newInstallEnv(t)
	p := paths.Paths{Root: e.root}
	if code, out := run(t, e.root, "install", "--role", "ingress", "--release-dir", makeRelease(t, 1, "v1.19.2", true), "--socks-port", fmt.Sprint(e.port)); code != 0 {
		t.Fatal(out)
	}
	good, err := os.ReadFile(p.Mihomo())
	if err != nil {
		t.Fatal(err)
	}
	nodeBefore, _ := os.ReadFile(p.Node())
	ctx := &Context{Paths: p}
	snap, err := captureInstallSnapshot(&installFlags{role: rules.RoleIngress}, p)
	if err != nil {
		t.Fatal(err)
	}
	if err := ctx.writeInstallJournal(snap, rules.RoleIngress); err != nil {
		t.Fatal(err)
	}
	writeFile(t, p.Node(), string(nodeBefore)+"# half-written upgrade\n", 0o640)
	crashedApply(t, e.root, apply.PhaseRestarted, good, withSocksPort(t, good, freePort(t)))

	if code, out := run(t, e.root, "apply", "--json"); code != 0 {
		t.Fatal(out)
	}
	if nodeAfter, _ := os.ReadFile(p.Node()); string(nodeAfter) != string(nodeBefore) {
		t.Fatalf("node.yaml не возвращён: %q", nodeAfter)
	}
	if now, _ := os.ReadFile(p.Mihomo()); string(now) != string(good) {
		t.Fatal("после отката install mihomo.yaml не прежний")
	}
	if j := operation(t, e.root, crashedID); j.Phase != apply.PhaseRolledBack {
		t.Fatalf("операция apply зафиксирована после отката install: %+v", j)
	}
}
