package apply

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/node"
	"github.com/feerichnii/vps_manager/server/internal/readiness"
)

// fakeRuntime — служба mihomo в памяти: работает ли она и на каком socks-port готова.
type fakeRuntime struct {
	running   bool
	readyPort int // 0 — не готова ни на каком порту
	restarts  int
	stops     int
	failStart bool
	asked     []int // socks-port, по которым спрашивали готовность
}

func (r *fakeRuntime) wire(cfg *Config) {
	cfg.Reload = func() ([]byte, error) {
		r.restarts++
		if r.failStart {
			return []byte("start failed"), errors.New("exit status 1")
		}
		r.running = true
		return nil, nil
	}
	cfg.Running = func() (bool, error) { return r.running, nil }
	cfg.Stop = func() ([]byte, error) { r.stops++; r.running = false; return nil, nil }
	cfg.Ready = func(_ context.Context, s readiness.Spec) readiness.Report {
		r.asked = append(r.asked, s.SocksPort)
		if r.running && s.SocksPort == r.readyPort {
			return readiness.Report{State: readiness.Healthy}
		}
		return readiness.Report{State: readiness.Down, Problem: "порт не слушается"}
	}
}

func nodeOnPort(port int) *node.Node {
	n := testNode()
	n.SocksPort = port
	return n
}

func journalConfig(t *testing.T) (Config, *fakeRuntime) {
	cfg, dir := baseConfig(t)
	cfg.OpsDir = filepath.Join(dir, "operations")
	rt := &fakeRuntime{}
	rt.wire(&cfg)
	return cfg, rt
}

func readJournal(t *testing.T, cfg Config, id string) *Journal {
	t.Helper()
	j, err := ReadOperation(cfg.OpsDir, id)
	if err != nil {
		t.Fatal(err)
	}
	return j
}

func snapshotExists(cfg Config, id string) bool {
	_, err := os.Stat(filepath.Join(cfg.OpsDir, id, snapshotName))
	return err == nil
}

// Порт A→B: B не поднялся, откат обязан проверять A (прежний конфиг), а не B.
func TestApplyRollbackProvesPreviousPortNotNew(t *testing.T) {
	cfg, rt := journalConfig(t)
	rt.readyPort = 7891
	if _, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example")); err != nil {
		t.Fatal(err)
	}
	onA, _ := os.ReadFile(cfg.OutPath)
	rt.asked = nil

	_, err := Apply(cfg, nodeOnPort(7892), rulesWith("a.example"))

	if codeOf(err) != apperr.ReloadFailedRolledBack {
		t.Fatalf("err = %v", err)
	}
	if got, _ := os.ReadFile(cfg.OutPath); string(got) != string(onA) {
		t.Fatal("конфиг с портом A не возвращён")
	}
	if len(rt.asked) != 2 || rt.asked[0] != 7892 || rt.asked[1] != 7891 {
		t.Fatalf("готовность спрашивали по портам %v, want [7892 7891]", rt.asked)
	}
	id := apperr.From(err).OperationID
	if j := readJournal(t, cfg, id); j.Phase != PhaseRolledBack || snapshotExists(cfg, id) {
		t.Fatalf("журнал %+v, снимок остался: %v", j, snapshotExists(cfg, id))
	}
}

func TestApplyJournalsBeforeMutationAndClosesOnCommit(t *testing.T) {
	cfg, rt := journalConfig(t)
	rt.readyPort = 7891
	if _, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example")); err != nil {
		t.Fatal(err)
	}
	prev, _ := os.ReadFile(cfg.OutPath)
	reload := cfg.Reload
	var during *Journal
	var snap []byte
	var snapMode os.FileMode
	cfg.Reload = func() ([]byte, error) {
		ops, _ := openOps(cfg.OpsDir, cfg.now)
		open := unfinished(ops, "")
		if len(open) == 1 {
			j := open[0].j
			during = &j
			snap, _ = os.ReadFile(filepath.Join(open[0].dir, snapshotName))
			if fi, err := os.Stat(filepath.Join(open[0].dir, snapshotName)); err == nil {
				snapMode = fi.Mode().Perm()
			}
		}
		return reload()
	}

	res, err := Apply(cfg, nodeOnPort(7891), rulesWith("b.example"))

	if err != nil {
		t.Fatal(err)
	}
	if during == nil || during.Phase != PhaseReplaced || !during.HadPrevious || !during.WasRunning {
		t.Fatalf("журнал во время restart: %+v", during)
	}
	if string(snap) != string(prev) || snapMode != 0o600 {
		t.Fatalf("снимок %q с правами %v", snap, snapMode)
	}
	if res.OperationID != during.ID || readJournal(t, cfg, res.OperationID).Phase != PhaseCommitted {
		t.Fatalf("результат %q, журнал %+v", res.OperationID, readJournal(t, cfg, res.OperationID))
	}
	if snapshotExists(cfg, res.OperationID) {
		t.Fatal("снимок с секретом остался после commit")
	}
	if fi, _ := os.Stat(cfg.OpsDir); fi.Mode().Perm() != 0o700 {
		t.Fatalf("права каталога журналов %v", fi.Mode().Perm())
	}
}

// crashAt — состояние после kill: журнал в фазе phase, на диске уже новый конфиг.
func crashAt(t *testing.T, cfg Config, phase Phase, prev, next []byte, wasRunning bool) string {
	t.Helper()
	o, err := begin(cfg.OpsDir, cfg.now, prev, prev != nil, wasRunning, "", nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(cfg.OutPath, next, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := o.set(phase, ""); err != nil {
		t.Fatal(err)
	}
	return o.j.ID
}

func appliedConfigs(t *testing.T, cfg Config, rt *fakeRuntime) (good, bad []byte) {
	t.Helper()
	rt.readyPort = 7891
	if _, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example")); err != nil {
		t.Fatal(err)
	}
	good, _ = os.ReadFile(cfg.OutPath)
	bad = []byte(strings.Replace(string(good), "socks-port: 7891", "socks-port: 7892", 1))
	if string(bad) == string(good) {
		t.Fatal("подмена порта не сработала")
	}
	return good, bad
}

func TestReconcileAfterKillRestoresSnapshot(t *testing.T) {
	for _, phase := range []Phase{PhaseReplaced, PhaseRestarted} {
		t.Run(string(phase), func(t *testing.T) {
			cfg, rt := journalConfig(t)
			good, bad := appliedConfigs(t, cfg, rt)
			id := crashAt(t, cfg, phase, good, bad, true)
			restarts := rt.restarts

			err := Reconcile(cfg.OpsDir, func() (Config, error) { return cfg, nil })

			if err != nil {
				t.Fatal(err)
			}
			if got, _ := os.ReadFile(cfg.OutPath); string(got) != string(good) {
				t.Fatal("снимок не возвращён")
			}
			if rt.restarts != restarts+1 || !rt.running {
				t.Fatalf("прежний конфиг не перезапущен: restarts %d→%d", restarts, rt.restarts)
			}
			if j := readJournal(t, cfg, id); j.Phase != PhaseRolledBack || snapshotExists(cfg, id) {
				t.Fatalf("журнал %+v", j)
			}
			// повтор ничего не делает
			if err := Reconcile(cfg.OpsDir, func() (Config, error) { t.Fatal("конфиг не нужен"); return cfg, nil }); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestReconcileAfterKillCommitsReadyRestart(t *testing.T) {
	cfg, rt := journalConfig(t)
	good, bad := appliedConfigs(t, cfg, rt)
	id := crashAt(t, cfg, PhaseRestarted, good, bad, true)
	rt.readyPort = 7892 // restart прошёл, новый конфиг работает
	restarts := rt.restarts

	if err := Reconcile(cfg.OpsDir, func() (Config, error) { return cfg, nil }); err != nil {
		t.Fatal(err)
	}

	if got, _ := os.ReadFile(cfg.OutPath); string(got) != string(bad) || rt.restarts != restarts {
		t.Fatal("готовый новый конфиг откатан")
	}
	if j := readJournal(t, cfg, id); j.Phase != PhaseCommitted {
		t.Fatalf("журнал %+v", j)
	}
}

func TestReconcileKillBeforeReplaceChangesNothing(t *testing.T) {
	cfg, rt := journalConfig(t)
	good, _ := appliedConfigs(t, cfg, rt)
	id := crashAt(t, cfg, PhasePrepared, good, good, true)
	restarts := rt.restarts
	orphan := filepath.Join(cfg.OpsDir, newOperationID(cfg.now()))
	if err := os.Mkdir(orphan, 0o700); err != nil {
		t.Fatal(err)
	}

	if err := Reconcile(cfg.OpsDir, func() (Config, error) { return cfg, nil }); err != nil {
		t.Fatal(err)
	}

	if rt.restarts != restarts {
		t.Fatal("restart без изменений")
	}
	if j := readJournal(t, cfg, id); j.Phase != PhaseRolledBack {
		t.Fatalf("журнал %+v", j)
	}
	if _, err := os.Stat(orphan); !os.IsNotExist(err) {
		t.Fatal("каталог без журнала не убран")
	}
}

func TestReconcileFailureIsRecoveryRequiredUntilApplySupersedes(t *testing.T) {
	cfg, rt := journalConfig(t)
	good, bad := appliedConfigs(t, cfg, rt)
	id := crashAt(t, cfg, PhaseReplaced, good, bad, true)
	rt.failStart = true

	err := Reconcile(cfg.OpsDir, func() (Config, error) { return cfg, nil })

	if e := apperr.From(err); e.Code != apperr.RecoveryRequired || e.OperationID != id {
		t.Fatalf("err = %+v", e)
	}
	if j := readJournal(t, cfg, id); j.Phase != PhaseRecoveryRequired || !snapshotExists(cfg, id) {
		t.Fatalf("журнал %+v, снимок: %v", j, snapshotExists(cfg, id))
	}
	if err := Reconcile(cfg.OpsDir, func() (Config, error) { return cfg, nil }); apperr.From(err).Code != apperr.RecoveryRequired {
		t.Fatalf("повтор: %v", err)
	}

	rt.failStart = false
	res, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example"))
	if err != nil {
		t.Fatal(err)
	}
	if j := readJournal(t, cfg, id); j.Phase != PhaseSuperseded || snapshotExists(cfg, id) || !strings.Contains(j.Problem, res.OperationID) {
		t.Fatalf("журнал %+v", j)
	}
}

func TestReconcileWithoutConfigIsRecoveryRequired(t *testing.T) {
	cfg, rt := journalConfig(t)
	good, bad := appliedConfigs(t, cfg, rt)
	id := crashAt(t, cfg, PhaseReplaced, good, bad, true)

	err := Reconcile(cfg.OpsDir, func() (Config, error) { return Config{}, errors.New("env не читается") })

	if e := apperr.From(err); e.Code != apperr.RecoveryRequired || e.OperationID != id {
		t.Fatalf("err = %+v", e)
	}
	if got, _ := os.ReadFile(cfg.OutPath); string(got) != string(bad) {
		t.Fatal("без настроек конфиг трогать нельзя")
	}
}

// Fresh install: конфига не было, служба не работала. Отказ — вернуть именно это: конфига нет, служба стоит.
func TestApplyFreshInstallFailureRestoresAbsence(t *testing.T) {
	cfg, rt := journalConfig(t)
	rt.readyPort = 0 // mihomo стартует, но готовым не становится

	_, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example"))

	if codeOf(err) != apperr.ReloadFailedRolledBack || !strings.Contains(err.Error(), "остановлена") {
		t.Fatalf("err = %v", err)
	}
	if _, err := os.Stat(cfg.OutPath); !os.IsNotExist(err) {
		t.Fatal("конфиг остался")
	}
	if rt.running || rt.stops != 1 {
		t.Fatalf("служба не остановлена: running %v, stops %d", rt.running, rt.stops)
	}
	if j := readJournal(t, cfg, apperr.From(err).OperationID); j.HadPrevious || j.WasRunning || j.Phase != PhaseRolledBack {
		t.Fatalf("журнал %+v", j)
	}
}

func TestApplyFreshInstallStopFailureIsDown(t *testing.T) {
	cfg, rt := journalConfig(t)
	cfg.Stop = func() ([]byte, error) { rt.stops++; return []byte("stop failed"), errors.New("exit status 1") }

	_, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example"))

	if codeOf(err) != apperr.ReloadFailedDown {
		t.Fatalf("err = %v", err)
	}
	if j := readJournal(t, cfg, apperr.From(err).OperationID); j.Phase != PhaseRecoveryRequired {
		t.Fatalf("журнал %+v", j)
	}
}

func TestApplyUnknownServiceStateChangesNothing(t *testing.T) {
	cfg, rt := journalConfig(t)
	cfg.Running = func() (bool, error) { return false, errors.New("systemctl show не ответил") }

	_, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example"))

	if codeOf(err) != apperr.Internal || rt.restarts != 0 {
		t.Fatalf("err = %v, restarts %d", err, rt.restarts)
	}
	if _, err := os.Stat(cfg.OutPath); !os.IsNotExist(err) {
		t.Fatal("конфиг записан")
	}
	if _, err := os.Stat(cfg.OpsDir); !os.IsNotExist(err) {
		t.Fatal("журнал начат без снимка состояния")
	}
}

func TestApplyCommitMarkerWriteFailureReturnsRecoveryRequired(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root обходит права на каталог")
	}
	cfg, rt := journalConfig(t)
	rt.readyPort = 7891
	origReady := cfg.Ready
	cfg.Ready = func(ctx context.Context, s readiness.Spec) readiness.Report {
		ops, _ := openOps(cfg.OpsDir, cfg.now)
		open := unfinished(ops, "")
		if len(open) == 1 {
			_ = os.Chmod(open[0].dir, 0o500)
		}
		return origReady(ctx, s)
	}

	_, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example"))
	if codeOf(err) != apperr.RecoveryRequired {
		t.Fatalf("err = %v", err)
	}
	id := apperr.From(err).OperationID
	if id == "" {
		t.Fatalf("ошибка без operation_id: %v", err)
	}
	_ = os.Chmod(filepath.Join(cfg.OpsDir, id), 0o700)
	if j := readJournal(t, cfg, id); j.Phase != PhaseRestarted || (j.HadPrevious && !snapshotExists(cfg, id)) {
		t.Fatalf("журнал %+v, снимок: %v", j, snapshotExists(cfg, id))
	}
}

func TestPruneKeepsUnfinishedAndRecentFinished(t *testing.T) {
	cfg, rt := journalConfig(t)
	good, bad := appliedConfigs(t, cfg, rt)
	stuck := crashAt(t, cfg, PhaseRecoveryRequired, good, bad, true)
	if err := os.WriteFile(cfg.OutPath, good, 0o600); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < keepFinished+3; i++ {
		o, err := begin(cfg.OpsDir, cfg.now, good, true, true, "", nil)
		if err != nil {
			t.Fatal(err)
		}
		_ = o.set(PhaseCommitted, "")
	}
	ops, _ := openOps(cfg.OpsDir, cfg.now)

	pruneOps(ops)

	ops, _ = openOps(cfg.OpsDir, cfg.now)
	if len(ops) != keepFinished+1 || len(unfinished(ops, "")) != 1 || unfinished(ops, "")[0].j.ID != stuck {
		t.Fatalf("осталось %d операций", len(ops))
	}
}
