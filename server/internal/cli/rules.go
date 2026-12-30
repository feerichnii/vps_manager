package cli

import (
	"context"
	"errors"
	"os"
	"path/filepath"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/apply"
	"github.com/feerichnii/vps_manager/server/internal/fsutil"
	"github.com/feerichnii/vps_manager/server/internal/node"
	"github.com/feerichnii/vps_manager/server/internal/rules"
)

type rulesShowResult struct {
	Revision string       `json:"revision"`
	Role     rules.Role   `json:"role"`
	Default  string       `json:"default"`
	Rules    []rules.Rule `json:"rules"`
}

// loadNode читает node.yaml; его отсутствие означает, что узел не установлен.
func loadNode(ctx *Context) (*node.Node, error) {
	n, err := node.Read(ctx.Paths.Node())
	switch {
	case errors.Is(err, os.ErrNotExist):
		return nil, apperr.Newf(apperr.NotInstalled, "нет %s: узел не установлен", ctx.show(ctx.Paths.Node()))
	case err != nil:
		return nil, apperr.Wrap(apperr.Validation, "node.yaml не проходит проверку", err)
	}
	return n, nil
}

// detectRole берёт роль из node.yaml; пусто, если узел не установлен.
func detectRole(ctx *Context) rules.Role {
	n, err := node.Read(ctx.Paths.Node())
	if err != nil {
		return ""
	}
	return n.Role
}

// readRules читает rules.yaml и проверяет его по выходам из node.yaml.
func readRules(ctx *Context, n *node.Node) (*rules.File, error) {
	f, err := rules.Read(ctx.Paths.Rules(), n.Names())
	switch {
	case errors.Is(err, os.ErrNotExist):
		return nil, apperr.Newf(apperr.NotInstalled, "нет %s: узел не установлен", ctx.show(ctx.Paths.Rules()))
	case err != nil:
		return nil, apperr.Wrap(apperr.Validation, "rules.yaml не проходит проверку", err)
	}
	if f.Role != n.Role {
		return nil, apperr.Newf(apperr.Validation, "роль в rules.yaml (%s) не совпадает с node.yaml (%s)", f.Role, n.Role)
	}
	return f, nil
}

func cmdRulesShow(ctx *Context, args []string) (any, error) {
	if len(args) != 0 {
		return nil, usageError{"rules show не принимает аргументов"}
	}
	n, err := loadNode(ctx)
	if err != nil {
		return nil, err
	}
	f, err := readRules(ctx, n)
	if err != nil {
		return nil, err
	}
	rev, err := rules.Revision(f)
	if err != nil {
		return nil, apperr.From(err)
	}
	return rulesShowResult{Revision: rev, Role: f.Role, Default: f.Default, Rules: f.Rules}, nil
}

type rulesReplaceResult struct {
	Revision string `json:"revision"`
	Changed  bool   `json:"changed"`
}

// lock берёт блокировку узла, откатывает прерванный install и доводит незавершённую операцию apply.
// Если восстановить не удалось — recovery_required, ничего не изменено.
func (c *Context) lock() (func(), error) { return c.lockReconciled(false) }

// lockForRepair — для apply, rollback и install: они сами применяют желаемое состояние и проверяют
// готовность, поэтому неудавшееся восстановление их не блокирует (успех закрывает его как superseded).
func (c *Context) lockForRepair() (func(), error) { return c.lockReconciled(true) }

func (c *Context) lockReconciled(repair bool) (func(), error) {
	unlock, err := c.lockOnly()
	if err != nil {
		return nil, err
	}
	// Сначала прерванный install: он мог заменить бинари, юниты и файлы. Apply, начатый этим install,
	// после отката закрывается без commit: готовый runtime уже описывает возвращённый узел.
	restored, err := c.recoverInterruptedInstall()
	if err != nil {
		unlock()
		return nil, err
	}
	cfg := func() (apply.Config, error) { return applyConfig(c) }
	if restored {
		err = apply.ReconcileAfterRestore(c.Paths.Operations(), c.Paths.Mihomo(), cfg)
	} else {
		err = apply.Reconcile(c.Paths.Operations(), cfg)
	}
	if err != nil && !(repair && apperr.From(err).Code == apperr.RecoveryRequired) {
		unlock()
		return nil, err
	}
	return unlock, nil
}

func (c *Context) lockOnly() (func(), error) {
	if _, err := os.Stat(c.Paths.Etc()); err != nil {
		return nil, apperr.Newf(apperr.NotInstalled, "нет %s: узел не установлен", c.show(c.Paths.Etc()))
	}
	wait := c.Env.LockWait
	if wait <= 0 {
		wait = DefaultLockWait
	}
	lctx, cancel := context.WithTimeout(context.Background(), wait)
	defer cancel()
	unlock, err := fsutil.Lock(lctx, filepath.Join(c.Paths.Etc(), ".lock"))
	if errors.Is(err, fsutil.ErrLocked) {
		return nil, apperr.Newf(apperr.Busy, "узел занят другой операцией rulesd (ждали %s), ничего не изменено", wait)
	}
	if err != nil {
		return nil, apperr.Wrap(apperr.Permission, "не удалось взять блокировку", err)
	}
	return unlock, nil
}

// cmdRulesReplace целиком заменяет правила; без совпадения ревизии ничего не пишет.
func cmdRulesReplace(ctx *Context, args []string) (any, error) {
	fs := newFlags("rules replace")
	file := fs.String("file", "", "YAML или JSON: default и rules")
	ifRev := fs.String("if-revision", "", "ревизия, на которой основаны правки (из rules show)")
	force := fs.Bool("force", false, "заменить без проверки ревизии")
	if err := fs.Parse(args); err != nil || fs.NArg() != 0 || *file == "" || (*ifRev == "" && !*force) {
		return nil, usageError{"rules replace --file F --if-revision REV (или --force)"}
	}
	data, err := os.ReadFile(*file)
	if err != nil {
		return nil, apperr.Wrap(apperr.Validation, "не удалось прочитать --file", err)
	}

	unlock, err := ctx.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()

	n, err := loadNode(ctx)
	if err != nil {
		return nil, err
	}
	cur, err := readRules(ctx, n)
	if err != nil {
		return nil, err
	}
	curRev, err := rules.Revision(cur)
	if err != nil {
		return nil, apperr.From(err)
	}
	if !*force && *ifRev != curRev {
		return nil, apperr.New(apperr.RevisionConflict, "правила изменились с момента чтения").WithDetail("текущая ревизия " + curRev)
	}

	next, err := rules.Parse(data, n.Role, n.Names())
	if err != nil {
		return nil, apperr.Wrap(apperr.Validation, "правила не проходят проверку", err)
	}
	if next.Role != n.Role {
		return nil, apperr.Newf(apperr.Validation, "роль в правилах (%s) не совпадает с узлом (%s)", next.Role, n.Role)
	}
	nextRev, err := rules.Revision(next)
	if err != nil {
		return nil, apperr.From(err)
	}
	if nextRev == curRev {
		return rulesReplaceResult{Revision: curRev}, nil
	}
	if err := rules.Save(ctx.Paths.Rules(), next, n.Names()); err != nil {
		return nil, apperr.Wrap(apperr.Internal, "не удалось записать rules.yaml", err)
	}
	return rulesReplaceResult{Revision: nextRev, Changed: true}, nil
}
