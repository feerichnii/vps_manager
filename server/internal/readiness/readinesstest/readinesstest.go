// Package readinesstest — поддельный работающий mihomo для тестов проверки готовности:
// SOCKS5-ответчик, /proc с владельцем порта и external-controller с секретом.
package readinesstest

import (
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"

	"gopkg.in/yaml.v3"
)

// MainPID — pid «mihomo», который сообщает поддельный systemctl.
const MainPID = 4242

const socketInode = "777001"

// Runtime — состояние подделки; поля можно менять по ходу теста.
type Runtime struct {
	ProcRoot       string
	SocksPort      int
	ControllerPort int

	mu         sync.Mutex
	silent     bool // порт принимает соединения, но SOCKS не отвечает
	loadedPort int  // socks-port, который сообщает controller
	secret     string
	// ConfigPath — конфиг, который «загружен»: /proxies и /rules отвечают по нему. Пусто — по
	// loadedProxies/loadedRules; если и их нет, /proxies пуст и /rules отсутствует (старый mihomo).
	ConfigPath    string
	loadedProxies []string
	loadedRules   int
	loadedSet     bool
}

// SetLoadedSet: controller сообщает другой набор выходов и правил (загружен не тот конфиг).
func (r *Runtime) SetLoadedSet(proxies []string, rules int) {
	r.mu.Lock()
	r.loadedProxies, r.loadedRules, r.loadedSet = proxies, rules, true
	r.mu.Unlock()
}

func (r *Runtime) loaded() (proxies []string, rules int, ok bool) {
	r.mu.Lock()
	path, set, lp, lr := r.ConfigPath, r.loadedSet, r.loadedProxies, r.loadedRules
	r.mu.Unlock()
	if set {
		return lp, lr, true
	}
	return LoadedSet(path)
}

// ServeLoadedSet отвечает на /proxies и /rules по конфигу path, как настоящий controller.
// Нет конфига — /proxies пуст, /rules — 404 (так отвечал бы mihomo без правил API).
func ServeLoadedSet(w http.ResponseWriter, req *http.Request, path string) bool {
	proxies, rules, ok := LoadedSet(path)
	switch req.URL.Path {
	case "/proxies":
		items := make([]string, 0, len(proxies))
		for _, name := range proxies {
			b, _ := json.Marshal(name)
			items = append(items, string(b)+`:{"type":"Direct","history":[]}`)
		}
		fmt.Fprintf(w, `{"proxies":{%s}}`, strings.Join(items, ","))
	case "/rules":
		if !ok {
			http.NotFound(w, req)
			return true
		}
		items := make([]string, rules)
		for i := range items {
			items[i] = `{"type":"Match","payload":"","proxy":"x"}`
		}
		fmt.Fprintf(w, `{"rules":[%s]}`, strings.Join(items, ","))
	default:
		return false
	}
	return true
}

// LoadedSet читает имена выходов/групп и число правил из конфига mihomo.
func LoadedSet(path string) (proxies []string, rules int, ok bool) {
	if path == "" {
		return nil, 0, false
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, 0, false
	}
	var c struct {
		Proxies []struct {
			Name string `yaml:"name"`
		} `yaml:"proxies"`
		Groups []struct {
			Name string `yaml:"name"`
		} `yaml:"proxy-groups"`
		Rules []string `yaml:"rules"`
	}
	if err := yaml.Unmarshal(data, &c); err != nil {
		return nil, 0, false
	}
	for _, p := range c.Proxies {
		proxies = append(proxies, p.Name)
	}
	for _, g := range c.Groups {
		proxies = append(proxies, g.Name)
	}
	return proxies, len(c.Rules), true
}

// Start: ln — SOCKS-порт (закрыть его = mihomo упал), procRoot — корень поддельного /proc.
// На приветствие SOCKS5 порт отвечает 05 00, любой другой трафик возвращает эхом.
func Start(t testing.TB, procRoot string, ln net.Listener, secret string) *Runtime {
	t.Helper()
	r := &Runtime{ProcRoot: procRoot, SocksPort: ln.Addr().(*net.TCPAddr).Port, secret: secret}
	r.loadedPort = r.SocksPort
	go r.serveSOCKS(ln)
	srv := httptest.NewServer(http.HandlerFunc(r.controller))
	t.Cleanup(srv.Close)
	u, _ := url.Parse(srv.URL)
	r.ControllerPort, _ = strconv.Atoi(u.Port())
	r.WriteProc(t, MainPID)
	return r
}

// WriteProc: порт слушает сокет процесса owner (не MainPID — чужой listener).
func (r *Runtime) WriteProc(t testing.TB, owner int) {
	t.Helper()
	if err := os.RemoveAll(r.ProcRoot); err != nil {
		t.Fatal(err)
	}
	table := "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n" +
		fmt.Sprintf("   0: 0100007F:%04X 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 %s 1 0000000000000000 100 0 0 10 0\n", r.SocksPort, socketInode)
	fdDir := filepath.Join(r.ProcRoot, strconv.Itoa(owner), "fd")
	for _, dir := range []string{filepath.Join(r.ProcRoot, "net"), fdDir, filepath.Join(r.ProcRoot, strconv.Itoa(MainPID), "fd")} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(r.ProcRoot, "net", "tcp"), []byte(table), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("socket:["+socketInode+"]", filepath.Join(fdDir, "5")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("/dev/null", filepath.Join(r.ProcRoot, strconv.Itoa(MainPID), "fd", "0")); err != nil && !os.IsExist(err) {
		t.Fatal(err)
	}
}

// SetSilent: порт принимает соединения, но SOCKS5 не отвечает.
func (r *Runtime) SetSilent(v bool) { r.mu.Lock(); r.silent = v; r.mu.Unlock() }

// SetLoadedSocksPort: controller сообщает другой socks-port (загружен не тот конфиг).
func (r *Runtime) SetLoadedSocksPort(p int) { r.mu.Lock(); r.loadedPort = p; r.mu.Unlock() }

// SetSecret: controller принимает только этот секрет.
func (r *Runtime) SetSecret(s string) { r.mu.Lock(); r.secret = s; r.mu.Unlock() }

// SystemctlShow — вывод `systemctl show -p ActiveState -p MainPID`.
func SystemctlShow(state string, pid int) string {
	return fmt.Sprintf("ActiveState=%s\nMainPID=%d\n", state, pid)
}

func (r *Runtime) serveSOCKS(ln net.Listener) {
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		go func() {
			defer c.Close()
			hello := make([]byte, 1)
			if _, err := io.ReadFull(c, hello); err != nil {
				return
			}
			if hello[0] != 0x05 {
				// не SOCKS: эхо, чтобы через порт можно было проверить проброс
				_, _ = c.Write(hello)
				_, _ = io.Copy(c, c)
				return
			}
			rest := make([]byte, 2)
			if _, err := io.ReadFull(c, rest); err != nil {
				return
			}
			r.mu.Lock()
			silent := r.silent
			r.mu.Unlock()
			if silent {
				_, _ = io.Copy(io.Discard, c)
				return
			}
			_, _ = c.Write([]byte{0x05, 0x00})
		}()
	}
}

func (r *Runtime) controller(w http.ResponseWriter, req *http.Request) {
	r.mu.Lock()
	secret, loaded := r.secret, r.loadedPort
	r.mu.Unlock()
	if req.Header.Get("Authorization") != "Bearer "+secret {
		http.Error(w, `{"message":"Unauthorized"}`, http.StatusUnauthorized)
		return
	}
	switch req.URL.Path {
	case "/configs":
		fmt.Fprintf(w, `{"port":0,"socks-port":%d,"mixed-port":0}`, loaded)
	case "/proxies", "/rules":
		r.mu.Lock()
		set, lp, lr := r.loadedSet, r.loadedProxies, r.loadedRules
		r.mu.Unlock()
		if !set {
			ServeLoadedSet(w, req, r.ConfigPath)
			return
		}
		if req.URL.Path == "/rules" {
			items := make([]string, lr)
			for i := range items {
				items[i] = `{"type":"Match","payload":"","proxy":"x"}`
			}
			fmt.Fprintf(w, `{"rules":[%s]}`, strings.Join(items, ","))
			return
		}
		items := make([]string, 0, len(lp))
		for _, name := range lp {
			b, _ := json.Marshal(name)
			items = append(items, string(b)+`:{"type":"Direct","history":[]}`)
		}
		fmt.Fprintf(w, `{"proxies":{%s}}`, strings.Join(items, ","))
	default:
		http.NotFound(w, req)
	}
}
