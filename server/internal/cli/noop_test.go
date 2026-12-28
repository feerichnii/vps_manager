package cli

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/feerichnii/vps_manager/server/internal/readiness/readinesstest"
)

type applyOutcome struct {
	Changed         bool   `json:"changed"`
	ConfigChanged   *bool  `json:"config_changed"`
	RuntimeRepaired *bool  `json:"runtime_repaired"`
	RuntimeState    string `json:"runtime_state"`
	OperationID     string `json:"operation_id"`
}

func applyJSON(t *testing.T, root string, args ...string) applyOutcome {
	t.Helper()
	code, out := run(t, root, append([]string{"apply", "--json"}, args...)...)
	if code != 0 {
		t.Fatalf("код %d: %s", code, out)
	}
	var o applyOutcome
	if err := json.Unmarshal([]byte(out), &o); err != nil || o.ConfigChanged == nil || o.RuntimeRepaired == nil {
		t.Fatalf("%v: %s", err, out)
	}
	return o
}

func systemctlCalls(t *testing.T, e *applyEnv) string {
	t.Helper()
	log, _ := os.ReadFile(e.sysLog)
	return strings.TrimSpace(string(log))
}

// Повторный apply здорового узла не трогает mihomo: соединения через него не рвутся.
func TestRepeatedHealthyApplyKeepsMihomoRunning(t *testing.T) {
	e := newApplyEnv(t)
	applyJSON(t, e.root)
	os.Remove(e.sysLog)

	o := applyJSON(t, e.root)

	if calls := systemctlCalls(t, e); calls != "" {
		t.Fatalf("systemctl при no-op: %q", calls)
	}
	if o.Changed || *o.ConfigChanged || *o.RuntimeRepaired || o.RuntimeState != "healthy" || o.OperationID != "" {
		t.Fatalf("%+v", o)
	}
	if _, out := run(t, e.root, "diff", "--json"); !strings.Contains(out, `"pending": false`) {
		t.Fatalf("diff после no-op: %s", out)
	}
}

func TestApplyRestartFlagRestartsUnchangedNode(t *testing.T) {
	e := newApplyEnv(t)
	applyJSON(t, e.root)
	os.Remove(e.sysLog)

	o := applyJSON(t, e.root, "--restart")

	if calls := systemctlCalls(t, e); calls != "restart selfvpn-mihomo.service" {
		t.Fatalf("systemctl: %q", calls)
	}
	if *o.ConfigChanged || *o.RuntimeRepaired || o.OperationID == "" {
		t.Fatalf("%+v", o)
	}
}

// Конфиг тот же, но mihomo остановлен: apply перезапускает его и сообщает runtime_repaired.
func TestApplyRepairsStoppedMihomo(t *testing.T) {
	e := newApplyEnv(t)
	applyJSON(t, e.root)
	state := t.TempDir()
	writeFile(t, filepath.Join(state, "stopped"), "", 0o644)
	fakeBin(t, "systemctl", fmt.Sprintf(`S=%s
if [ "$1" = show ]; then
  if [ -f $S/stopped ]; then printf 'ActiveState=inactive\nMainPID=0\n'; else printf 'ActiveState=active\nMainPID=%d\n'; fi
  exit 0
fi
echo "$@" >> %s
[ "$1" = restart ] && rm -f $S/stopped
exit 0`, state, readinesstest.MainPID, e.sysLog))
	os.Remove(e.sysLog)

	o := applyJSON(t, e.root)

	if calls := systemctlCalls(t, e); calls != "restart selfvpn-mihomo.service" {
		t.Fatalf("systemctl: %q", calls)
	}
	if *o.ConfigChanged || !*o.RuntimeRepaired || o.RuntimeState != "healthy" {
		t.Fatalf("%+v", o)
	}
}
