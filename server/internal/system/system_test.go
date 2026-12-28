package system

import (
	"context"
	"errors"
	"reflect"
	"strings"
	"testing"
	"time"
)

type call struct {
	name     string
	args     []string
	deadline time.Duration
}

func record(t *testing.T, out string, err error) *[]call {
	t.Helper()
	var calls []call
	restore := SetRunner(func(ctx context.Context, name string, args ...string) ([]byte, error) {
		d, ok := ctx.Deadline()
		if !ok {
			t.Fatal("вызов без срока")
		}
		calls = append(calls, call{name: name, args: args, deadline: time.Until(d)})
		return []byte(out), err
	})
	t.Cleanup(restore)
	return &calls
}

func TestRunAsWrapsInRunuserWithDeadline(t *testing.T) {
	calls := record(t, "ok\n", nil)
	if _, err := RunAs("selfvpn-link", "ssh-keygen", "-l", "-f", "k"); err != nil {
		t.Fatal(err)
	}
	if _, err := Run("true"); err != nil {
		t.Fatal(err)
	}
	got := *calls
	if len(got) != 2 {
		t.Fatalf("%+v", got)
	}
	if got[0].name != "runuser" || !reflect.DeepEqual(got[0].args, []string{"-u", "selfvpn-link", "--", "ssh-keygen", "-l", "-f", "k"}) {
		t.Errorf("runuser: %+v", got[0])
	}
	if got[1].name != "true" || len(got[1].args) != 0 {
		t.Errorf("run: %+v", got[1])
	}
	for _, c := range got {
		if c.deadline <= 0 || c.deadline > defaultTimeout {
			t.Errorf("срок %v вне (0, %v]", c.deadline, defaultTimeout)
		}
	}
}

func TestSystemctlTimeoutUsesItsOwnDeadline(t *testing.T) {
	calls := record(t, "", nil)

	if _, err := SystemctlTimeout(3*time.Second, "restart", "selfvpn-mihomo.service"); err != nil {
		t.Fatal(err)
	}

	c := (*calls)[0]
	if c.name != "systemctl" || c.deadline <= 0 || c.deadline > 3*time.Second {
		t.Fatalf("%+v", c)
	}
}

func TestRunTimeoutHungProgramReportsDeadline(t *testing.T) {
	restore := SetRunner(func(ctx context.Context, _ string, _ ...string) ([]byte, error) {
		<-ctx.Done()
		return []byte("partial"), errors.New("signal: killed")
	})
	t.Cleanup(restore)
	start := time.Now()

	out, err := RunTimeout(50*time.Millisecond, "systemctl", "restart", "x")

	if !errors.Is(err, context.DeadlineExceeded) || string(out) != "partial" {
		t.Fatalf("out %q, err %v", out, err)
	}
	if time.Since(start) > 2*time.Second {
		t.Fatal("срок не соблюдён")
	}
}

func TestIsActiveNeedsExactlyActive(t *testing.T) {
	record(t, "active\n", nil)
	if !IsActive("selfvpn-mihomo.service") {
		t.Error("active должен считаться запущенным")
	}

	record(t, "activating\n", nil)
	if IsActive("selfvpn-mihomo.service") {
		t.Error("activating — ещё не active")
	}

	record(t, "active\n", errors.New("exit status 3"))
	if IsActive("selfvpn-mihomo.service") {
		t.Error("ошибка systemctl — не active")
	}
}

func TestSetRunnerRestores(t *testing.T) {
	restore := SetRunner(func(context.Context, string, ...string) ([]byte, error) { return nil, nil })
	restore()
	if reflect.ValueOf(runner).Pointer() != reflect.ValueOf(Runner(execRunner)).Pointer() {
		t.Error("runner не восстановлен")
	}
}

func TestTail(t *testing.T) {
	if got := Tail([]byte("  short \n")); got != "short" {
		t.Errorf("%q", got)
	}
	long := strings.Repeat("x", 900) + "END"
	got := Tail([]byte(long))
	if !strings.HasPrefix(got, "...") || !strings.HasSuffix(got, "END") || len(got) != 803 {
		t.Errorf("len %d", len(got))
	}
}
