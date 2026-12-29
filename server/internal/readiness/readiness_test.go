package readiness_test

import (
	"context"
	"errors"
	"net"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/feerichnii/vps_manager/server/internal/readiness"
	"github.com/feerichnii/vps_manager/server/internal/readiness/readinesstest"
)

const secret = "test-controller-secret"

type world struct {
	rt     *readinesstest.Runtime
	ln     net.Listener
	show   string
	prober readiness.Prober
	spec   readiness.Spec
}

func newWorld(t *testing.T) *world {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	w := &world{ln: ln, show: readinesstest.SystemctlShow("active", readinesstest.MainPID)}
	w.rt = readinesstest.Start(t, filepath.Join(t.TempDir(), "proc"), ln, secret)
	w.prober = readiness.Prober{
		ProcRoot:  w.rt.ProcRoot,
		Systemctl: func(...string) ([]byte, error) { return []byte(w.show), nil },
		Step:      300 * time.Millisecond,
	}
	w.spec = readiness.Spec{Unit: "selfvpn-mihomo.service", SocksPort: w.rt.SocksPort, ControllerPort: w.rt.ControllerPort, ControllerSecret: secret}
	return w
}

func (w *world) check(t *testing.T) readiness.Report {
	t.Helper()
	return w.prober.Check(context.Background(), w.spec)
}

func expect(t *testing.T, r readiness.Report, state readiness.State, problem string) {
	t.Helper()
	if r.State != state || !strings.Contains(r.Problem, problem) {
		t.Fatalf("got %q (%s), want %q containing %q", r.State, r.Problem, state, problem)
	}
}

func TestHealthyRuntime(t *testing.T) {
	w := newWorld(t)

	r := w.check(t)

	expect(t, r, readiness.Healthy, "")
	if !r.State.Ready() {
		t.Fatal("healthy не считается готовым")
	}
}

func TestForeignListenerIsDown(t *testing.T) {
	w := newWorld(t)
	w.rt.WriteProc(t, 9999)

	r := w.check(t)

	expect(t, r, readiness.Down, "слушает не mihomo")
	if r.State.Ready() {
		t.Fatal("чужой listener дал ready")
	}
}

func TestActiveWithoutSocksIsDown(t *testing.T) {
	w := newWorld(t)
	w.rt.SetSilent(true)

	expect(t, w.check(t), readiness.Down, "SOCKS5")
}

func TestPortNotListeningIsDown(t *testing.T) {
	w := newWorld(t)
	w.spec.SocksPort++ // в таблице сокетов такого порта нет

	expect(t, w.check(t), readiness.Down, "не слушается")
}

func TestWrongControllerSecretIsDown(t *testing.T) {
	w := newWorld(t)
	w.rt.SetSecret("other-secret")

	r := w.check(t)

	expect(t, r, readiness.Down, "отверг MIHOMO_SECRET")
	if strings.Contains(r.Problem, secret) || strings.Contains(r.Problem, "other-secret") {
		t.Fatalf("секрет в сообщении: %s", r.Problem)
	}
}

func TestOtherLoadedConfigIsDown(t *testing.T) {
	w := newWorld(t)
	w.rt.SetLoadedSocksPort(w.rt.SocksPort + 1)

	expect(t, w.check(t), readiness.Down, "socks-port")
}

func TestControllerSilentIsDegraded(t *testing.T) {
	w := newWorld(t)
	ln, _ := net.Listen("tcp", "127.0.0.1:0")
	w.spec.ControllerPort = ln.Addr().(*net.TCPAddr).Port
	ln.Close()

	r := w.check(t)

	expect(t, r, readiness.Degraded, "controller не отвечает")
	if !r.State.Ready() {
		t.Fatal("degraded — трафик идёт, применение не должно откатываться")
	}
}

func TestUnitStates(t *testing.T) {
	cases := []struct {
		show  string
		state readiness.State
	}{
		{readinesstest.SystemctlShow("inactive", 0), readiness.Down},
		{readinesstest.SystemctlShow("failed", 0), readiness.Down},
		{readinesstest.SystemctlShow("activating", 0), readiness.Starting},
		{readinesstest.SystemctlShow("active", 0), readiness.Down},
		{"", readiness.Unknown},
	}
	for _, c := range cases {
		w := newWorld(t)
		w.show = c.show

		if r := w.check(t); r.State != c.state {
			t.Errorf("%q: got %q (%s), want %q", c.show, r.State, r.Problem, c.state)
		}
	}
}

func TestRunningFollowsActiveState(t *testing.T) {
	for show, want := range map[string]bool{
		readinesstest.SystemctlShow("active", 1):     true,
		readinesstest.SystemctlShow("activating", 0): true,
		readinesstest.SystemctlShow("inactive", 0):   false,
		readinesstest.SystemctlShow("failed", 0):     false,
	} {
		p := readiness.Prober{Systemctl: func(...string) ([]byte, error) { return []byte(show), nil }}
		if got, err := p.Running("x.service"); err != nil || got != want {
			t.Errorf("%q: %v %v", show, got, err)
		}
	}
	for _, p := range []readiness.Prober{
		{Systemctl: func(...string) ([]byte, error) { return nil, errors.New("no systemd") }},
		{Systemctl: func(...string) ([]byte, error) { return []byte(""), nil }},
	} {
		if _, err := p.Running("x.service"); err == nil {
			t.Error("неизвестное состояние должно быть ошибкой")
		}
	}
}

func TestSystemctlFailureIsUnknown(t *testing.T) {
	w := newWorld(t)
	w.prober.Systemctl = func(...string) ([]byte, error) { return nil, errors.New("exec: systemctl not found") }

	expect(t, w.check(t), readiness.Unknown, "systemctl")
}

func TestWithoutProcOwnershipIsUnknown(t *testing.T) {
	w := newWorld(t)
	w.prober.ProcRoot = filepath.Join(t.TempDir(), "no-proc")

	r := w.check(t)

	expect(t, r, readiness.Unknown, "кто слушает порт")
	if r.State.Ready() {
		t.Fatal("недоказанная принадлежность порта дала ready")
	}
}

func TestWaitUntilStartingBecomesHealthy(t *testing.T) {
	w := newWorld(t)
	var calls atomic.Int32
	w.prober.Systemctl = func(...string) ([]byte, error) {
		if calls.Add(1) < 3 {
			return []byte(readinesstest.SystemctlShow("activating", 0)), nil
		}
		return []byte(w.show), nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	expect(t, w.prober.Wait(ctx, w.spec), readiness.Healthy, "")
}

func TestWaitReturnsLastVerdictAtDeadline(t *testing.T) {
	w := newWorld(t)
	w.ln.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	start := time.Now()

	r := w.prober.Wait(ctx, w.spec)

	expect(t, r, readiness.Down, "SOCKS5")
	if took := time.Since(start); took > 3*time.Second {
		t.Fatalf("Wait не уложился в срок: %v", took)
	}
}

// F09: тот же порт и секрет, но другой набор выходов или правил — это не verified.
func TestSameTransportDifferentRuleSetIsDown(t *testing.T) {
	w := newWorld(t)
	w.spec.ExpectedProxies = []string{"egress", "egress-1"}
	w.spec.ExpectedRules = 3

	w.rt.SetLoadedSet([]string{"egress", "egress-1"}, 3)
	if r := w.check(t); r.State != readiness.Healthy || !r.ConfigVerified {
		t.Fatalf("совпадающий набор: %+v", r)
	}
	w.rt.SetLoadedSet([]string{"egress"}, 3)
	expect(t, w.check(t), readiness.Down, "без выхода")
	w.rt.SetLoadedSet([]string{"egress", "egress-1"}, 2)
	expect(t, w.check(t), readiness.Down, "правил")
}

// Без ожиданий (старый вызывающий код) проверяются только порт и секрет.
func TestNoExpectedSetKeepsPortAndSecretCheck(t *testing.T) {
	w := newWorld(t)
	w.rt.SetLoadedSet([]string{"whatever"}, 99)
	if r := w.check(t); r.State != readiness.Healthy {
		t.Fatalf("%+v", r)
	}
}
