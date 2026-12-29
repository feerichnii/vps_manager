package apply

import (
	"context"
	"os"
	"strings"
	"testing"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/readiness"
	"github.com/feerichnii/vps_manager/server/internal/render"
)

func appliedOnce(t *testing.T) (Config, *fakeRuntime) {
	t.Helper()
	cfg, rt := journalConfig(t)
	rt.readyPort = 7891
	if _, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example")); err != nil {
		t.Fatal(err)
	}
	return cfg, rt
}

func countOps(t *testing.T, cfg Config) int {
	t.Helper()
	ops, err := openOps(cfg.OpsDir, cfg.now)
	if err != nil {
		t.Fatal(err)
	}
	return len(ops)
}

func TestRepeatedHealthyApplyDoesNotRestart(t *testing.T) {
	cfg, rt := appliedOnce(t)
	restarts, ops := rt.restarts, countOps(t, cfg)

	res, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example"))

	if err != nil {
		t.Fatal(err)
	}
	if rt.restarts != restarts {
		t.Fatal("здоровый узел перезапущен: соединения оборваны")
	}
	if res.Changed || *res.ConfigChanged || *res.RuntimeRepaired || res.RuntimeState != "healthy" || res.OperationID != "" {
		t.Fatalf("%+v", res)
	}
	if countOps(t, cfg) != ops {
		t.Fatal("no-op завёл журнал операции")
	}
}

func TestApplyRepairsStoppedServiceWithSameConfig(t *testing.T) {
	cfg, rt := appliedOnce(t)
	before, _ := os.ReadFile(cfg.OutPath)
	rt.running = false
	restarts := rt.restarts

	res, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example"))

	if err != nil {
		t.Fatal(err)
	}
	if rt.restarts != restarts+1 || *res.ConfigChanged || !*res.RuntimeRepaired || res.RuntimeState != "healthy" {
		t.Fatalf("restarts %d→%d, %+v", restarts, rt.restarts, res)
	}
	if !strings.Contains(strings.Join(res.Warnings, ";"), "выполнен перезапуск с тем же конфигом") {
		t.Fatalf("warnings %v", res.Warnings)
	}
	if now, _ := os.ReadFile(cfg.OutPath); string(now) != string(before) {
		t.Fatal("конфиг изменился при repair")
	}
	if j := readJournal(t, cfg, res.OperationID); j.Phase != PhaseCommitted {
		t.Fatalf("repair без журнала: %+v", j)
	}
}

// runtime drift: служба «работает», но её порт молчит — перезапуск, после него узел готов.
func TestApplyRepairsRuntimeDrift(t *testing.T) {
	cfg, rt := appliedOnce(t)
	rt.readyPort = 0
	reload := cfg.Reload
	cfg.Reload = func() ([]byte, error) { rt.readyPort = 7891; return reload() }

	res, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example"))

	if err != nil || !*res.RuntimeRepaired || *res.ConfigChanged {
		t.Fatalf("%+v %v", res, err)
	}
}

func TestNoopWithUnknownRuntimeIsNotSuccess(t *testing.T) {
	cfg, rt := appliedOnce(t)
	cfg.Check = func(context.Context, readiness.Spec) readiness.Report {
		return readiness.Report{State: readiness.Unknown, Problem: "нет /proc"}
	}
	restarts := rt.restarts

	_, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example"))

	if codeOf(err) != apperr.Internal || !strings.Contains(err.Error(), "нет /proc") || rt.restarts != restarts {
		t.Fatalf("err %v, restarts %d→%d", err, restarts, rt.restarts)
	}
}

func TestNoopWaitsForStartingRuntime(t *testing.T) {
	cfg, rt := appliedOnce(t)
	cfg.Check = func(context.Context, readiness.Spec) readiness.Report {
		return readiness.Report{State: readiness.Starting, Problem: "служба запускается"}
	}
	restarts := rt.restarts

	res, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example"))

	if err != nil || rt.restarts != restarts || *res.RuntimeRepaired {
		t.Fatalf("%+v %v", res, err)
	}
}

func TestChangedSecretGenerationIsNotNoop(t *testing.T) {
	cfg, rt := appliedOnce(t)
	cfg.Getenv = func(k string) string {
		if k == render.SecretsGenerationEnv {
			return "2"
		}
		return testEnv(k)
	}
	restarts := rt.restarts

	res, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example"))

	if err != nil || !res.Changed || !*res.ConfigChanged || rt.restarts != restarts+1 {
		t.Fatalf("%+v %v", res, err)
	}
}

func TestForceRestartsUnchangedHealthyNode(t *testing.T) {
	cfg, rt := appliedOnce(t)
	cfg.Force = true
	restarts := rt.restarts

	res, err := Apply(cfg, nodeOnPort(7891), rulesWith("a.example"))

	if err != nil || rt.restarts != restarts+1 || *res.ConfigChanged || *res.RuntimeRepaired {
		t.Fatalf("%+v %v", res, err)
	}
}
