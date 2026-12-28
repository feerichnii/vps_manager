// Package readinesstest — поддельный работающий mihomo для тестов проверки готовности:
// SOCKS5-ответчик, /proc с владельцем порта и external-controller с секретом.
package readinesstest

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"testing"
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
	case "/proxies":
		fmt.Fprint(w, `{"proxies":{}}`)
	default:
		http.NotFound(w, req)
	}
}
