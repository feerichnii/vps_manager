package cli

import (
	"context"
	"fmt"
	"os"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/apply"
	"github.com/feerichnii/vps_manager/server/internal/fsutil"
	"github.com/feerichnii/vps_manager/server/internal/node"
	"github.com/feerichnii/vps_manager/server/internal/paths"
	"github.com/feerichnii/vps_manager/server/internal/readiness"
	"github.com/feerichnii/vps_manager/server/internal/render"
	"github.com/feerichnii/vps_manager/server/internal/rules"
	"github.com/feerichnii/vps_manager/server/internal/system"
)

// applyConfig собирает настройки apply для установленного узла.
func applyConfig(ctx *Context) (apply.Config, error) {
	if _, err := os.Stat(ctx.Paths.MihomoBin()); err != nil {
		return apply.Config{}, apperr.Newf(apperr.NotInstalled, "нет %s: ядро mihomo не установлено", ctx.show(ctx.Paths.MihomoBin()))
	}
	getenv, err := ctx.envSnapshot()
	if err != nil {
		return apply.Config{}, err
	}
	secret := getenv("MIHOMO_SECRET")
	if secret == "" {
		return apply.Config{}, apperr.Newf(apperr.Validation, "в %s нет MIHOMO_SECRET: контроллер mihomo остался бы без пароля, повторите install", ctx.show(ctx.Paths.Env()))
	}
	if getenv(render.SecretsGenerationEnv) == "" {
		if err := ctx.ensureSecretsGeneration(); err != nil {
			return apply.Config{}, err
		}
		if getenv, err = ctx.envSnapshot(); err != nil {
			return apply.Config{}, err
		}
	}
	prober := ctx.prober()
	return apply.Config{
		OutPath:    ctx.Paths.Mihomo(),
		CoreBin:    ctx.Paths.MihomoBin(),
		HistoryDir: ctx.Paths.History(),
		OpsDir:     ctx.Paths.Operations(),
		Group:      paths.ServiceUser,
		FileMode:   0o640,
		Getenv:     getenv,
		Reload: func() ([]byte, error) {
			return system.SystemctlTimeout(DefaultReloadTimeout, "restart", paths.MihomoUnit)
		},
		Ready: func(rctx context.Context, s readiness.Spec) readiness.Report {
			s.Unit = paths.MihomoUnit
			return prober.Wait(rctx, s)
		},
		ReadyTimeout: ctx.Env.PortWait,
		Check: func(rctx context.Context, s readiness.Spec) readiness.Report {
			s.Unit = paths.MihomoUnit
			return prober.Check(rctx, s)
		},
		Running: func() (bool, error) { return prober.Running(paths.MihomoUnit) },
		Stop: func() ([]byte, error) {
			return system.SystemctlTimeout(DefaultReloadTimeout, "stop", paths.MihomoUnit)
		},
	}, nil
}

func (c *Context) prober() readiness.Prober {
	return readiness.Prober{ProcRoot: c.Paths.Proc(), Systemctl: system.Systemctl}
}

func readinessSpec(n *node.Node, secret string) readiness.Spec {
	return readiness.Spec{Unit: paths.MihomoUnit, SocksPort: n.SocksPort, ControllerPort: n.ControllerPort, ControllerSecret: secret}
}

// cmdApply применяет желаемое состояние. Тот же конфиг при готовом mihomo — no-op без перезапуска;
// mihomo не работает — перезапуск с тем же конфигом (runtime_repaired). --restart перезапускает всегда.
// --operation-id — ID от клиента: по нему спрашивают статус (operation ID), его повтор не выполняет apply снова.
func cmdApply(ctx *Context, args []string) (any, error) {
	fs := newFlags("apply")
	restart := fs.Bool("restart", false, "перезапустить mihomo, даже если конфиг не изменился")
	opID := fs.String("operation-id", "", "ID операции от клиента")
	if err := fs.Parse(args); err != nil || fs.NArg() != 0 {
		return nil, usageError{"apply [--restart] [--operation-id OP]"}
	}
	if err := validOperationFlag(*opID); err != nil {
		return nil, err
	}
	unlock, err := ctx.lockForRepair()
	if err != nil {
		return nil, err
	}
	defer unlock()
	req := apply.Request{ID: *opID, Kind: "apply", Params: fmt.Sprintf("restart=%t", *restart)}
	return ctx.runRequest(req, func(t *apply.Ticket) (any, error) {
		return applyTicket(ctx, *restart, t)
	})
}

func applyLocked(ctx *Context, restart bool) (*apply.Result, error) {
	return applyTicket(ctx, restart, nil)
}

func applyTicket(ctx *Context, restart bool, t *apply.Ticket) (*apply.Result, error) {
	n, err := loadNode(ctx)
	if err != nil {
		return nil, err
	}
	f, err := readRules(ctx, n)
	if err != nil {
		return nil, err
	}
	cfg, err := applyConfig(ctx)
	if err != nil {
		return nil, err
	}
	cfg.Force, cfg.Ticket = restart, t
	return apply.Apply(cfg, n, f)
}

type historyEntry struct {
	apply.Entry
	Applied bool `json:"applied"` // этот набор сейчас работает в mihomo
}

type historyResult struct {
	Entries []historyEntry `json:"entries"`
}

func cmdHistory(ctx *Context, args []string) (any, error) {
	if len(args) != 0 {
		return nil, usageError{"history не принимает аргументов"}
	}
	if _, err := loadNode(ctx); err != nil {
		return nil, err
	}
	list, err := apply.ListHistory(ctx.Paths.History())
	if err != nil {
		return nil, apperr.From(err)
	}
	cfg, _ := os.ReadFile(ctx.Paths.Mihomo())
	appliedRev, _ := render.Revisions(cfg)
	res := historyResult{Entries: []historyEntry{}}
	marked := false
	for _, e := range list {
		he := historyEntry{Entry: e}
		if !marked && appliedRev != "" && e.Revision == appliedRev {
			he.Applied, marked = true, true
		}
		res.Entries = append(res.Entries, he)
	}
	return res, nil
}

type rollbackResult struct {
	*apply.Result
	RestoredID string `json:"restored_id"`
}

// cmdRollback возвращает в работу набор правил из истории и применяет его. Это откат набора
// правил (rules.yaml), а не узла: node.yaml и секреты остаются текущими. Если применение не
// удалось, rules.yaml остаётся таким, каким был, а runtime откатывает транзакция apply.
func cmdRollback(ctx *Context, args []string) (any, error) {
	fs := newFlags("rollback")
	opID := fs.String("operation-id", "", "ID операции от клиента")
	if err := fs.Parse(args); err != nil || fs.NArg() != 1 {
		return nil, usageError{"rollback [--operation-id OP] ID"}
	}
	if err := validOperationFlag(*opID); err != nil {
		return nil, err
	}
	id := fs.Arg(0)
	unlock, err := ctx.lockForRepair()
	if err != nil {
		return nil, err
	}
	defer unlock()
	req := apply.Request{ID: *opID, Kind: "rollback", Params: "history=" + id}
	return ctx.runRequest(req, func(t *apply.Ticket) (any, error) {
		return rollbackTicket(ctx, id, t)
	})
}

func rollbackTicket(ctx *Context, id string, t *apply.Ticket) (any, error) {
	n, err := loadNode(ctx)
	if err != nil {
		return nil, err
	}
	old, err := os.ReadFile(ctx.Paths.Rules())
	if err != nil {
		return nil, apperr.Newf(apperr.NotInstalled, "нет %s: узел не установлен", ctx.show(ctx.Paths.Rules()))
	}
	f, _, err := apply.ReadHistory(ctx.Paths.History(), id)
	if err != nil {
		return nil, apperr.Wrap(apperr.Validation, "запись истории "+id+" недоступна", err)
	}
	if f.Role != n.Role {
		return nil, apperr.Newf(apperr.Validation, "в записи роль %s, а у узла %s", f.Role, n.Role)
	}
	if err := rules.Validate(f, n.Names()); err != nil {
		return nil, apperr.Wrap(apperr.Validation, "запись истории не подходит к текущему node.yaml", err)
	}
	if err := rules.Save(ctx.Paths.Rules(), f, n.Names()); err != nil {
		return nil, apperr.Wrap(apperr.Internal, "не удалось записать rules.yaml", err)
	}
	res, err := applyTicket(ctx, false, t)
	if err != nil {
		if rerr := restoreRules(ctx, old); rerr != nil {
			return nil, rulesNotRestored(err, rerr)
		}
		return nil, err
	}
	return rollbackResult{Result: res, RestoredID: id}, nil
}

// rulesNotRestored: применение записи истории не удалось, а вернуть прежний rules.yaml не вышло —
// на диске набор, который не работает в mihomo. Нужна ручная проверка, а не повтор.
func rulesNotRestored(applyErr, restoreErr error) error {
	e := apperr.From(applyErr)
	return apperr.New(apperr.RecoveryRequired, "rollback не применился, и прежний rules.yaml не восстановлен").
		WithDetail(e.Code + ": " + e.Error() + "; восстановление: " + restoreErr.Error())
}

func restoreRules(ctx *Context, data []byte) error {
	return fsutil.WriteFileAtomic(ctx.Paths.Rules(), data, 0o640, paths.ServiceUser)
}
