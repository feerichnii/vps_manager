// Package cli — подкоманды rulesd. Контракт (api: 1): каждая команда пишет в stdout
// ровно один JSON-объект и выходит с кодом 0; при ошибке — {"error":{...}} и код ≠ 0.
package cli

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/envfile"
	"github.com/feerichnii/vps_manager/server/internal/paths"
)

// APIVersion растёт при несовместимых изменениях формата ответов.
const APIVersion = 1

// Сроки серверных шагов. Худший случай apply/rollback — lock + восстановление прерванной операции
// (restart + готовность) + mihomo -t + restart + готовность + откат (restart + готовность)
// ≈ 15+40+30+30+10+40 = 165 с; клиент ждёт ответа дольше (RulesdClient). Прочие мутации до своей
// работы тратят не больше lock + восстановление = 55 с.
const (
	DefaultLockWait      = 15 * time.Second
	DefaultReloadTimeout = 30 * time.Second
)

const (
	exitOK    = 0
	exitError = 1
	exitUsage = 2
)

// Env — всё, что команды берут снаружи; тесты подменяют.
type Env struct {
	Version string
	Geteuid func() int
	// PortWait — сколько ждать доказанной готовности mihomo после reload (и порта ссылки в link add);
	// 0 — apply.DefaultReadyWait.
	PortWait time.Duration
	// LockWait — сколько ждать блокировку, занятую другой операцией; 0 — DefaultLockWait.
	LockWait time.Duration
	// SkipPortCheck отключает проверку «порт занят» в install (для тестов).
	SkipPortCheck bool
	Stdout        io.Writer
	Stderr        io.Writer
}

func (e Env) euid() int {
	if e.Geteuid != nil {
		return e.Geteuid()
	}
	return os.Geteuid()
}

// IgnoreHangup: обрыв SSH-сессии (SIGHUP) не должен убить операцию между заменой конфига
// и проверкой runtime — она доводится до конца или отката, а результат спрашивают отдельно.
func IgnoreHangup() { signal.Ignore(syscall.SIGHUP) }

// Context передаётся каждой команде.
type Context struct {
	Env     Env
	Paths   paths.Paths
	envFile map[string]string
}

// env — /etc/selfvpn/env, прочитанный один раз за команду: все шаги операции видят один снимок.
// Окружение процесса не подмешивается. Файла нет — ошибка: его создаёт install до первого apply.
func (c *Context) env() (map[string]string, error) {
	if c.envFile != nil {
		return c.envFile, nil
	}
	m, err := envfile.Load(c.Paths.Env())
	var syntax *envfile.SyntaxError
	switch {
	case errors.Is(err, os.ErrNotExist):
		return nil, apperr.Newf(apperr.NotInstalled, "нет %s: повторите install", c.show(c.Paths.Env()))
	case errors.As(err, &syntax):
		return nil, apperr.Wrap(apperr.Validation, c.show(c.Paths.Env())+" повреждён", err)
	case err != nil:
		return nil, apperr.Wrap(apperr.Permission, "не удалось прочитать "+c.show(c.Paths.Env()), err)
	}
	c.envFile = m
	return m, nil
}

// envSnapshot — копия env для одной операции: дальнейшие правки Context её не меняют.
func (c *Context) envSnapshot() (func(string) string, error) {
	m, err := c.env()
	if err != nil {
		return nil, err
	}
	cp := make(map[string]string, len(m))
	for k, v := range m {
		cp[k] = v
	}
	return envfile.Getter(cp, nil), nil
}

// show убирает тестовый --root из пути, чтобы в сообщениях были настоящие пути.
func (c *Context) show(p string) string { return strings.TrimPrefix(p, c.Paths.Root) }

type usageError struct{ msg string }

func (u usageError) Error() string { return u.msg }

// Main разбирает аргументы, запускает команду и возвращает код выхода.
func Main(args []string, env Env) int {
	if env.Stdout == nil {
		env.Stdout = os.Stdout
	}
	if env.Stderr == nil {
		env.Stderr = os.Stderr
	}
	args, root, err := splitGlobal(args)
	if err != nil {
		return fail(env, err)
	}
	ctx := &Context{Env: env, Paths: paths.Paths{Root: root}}

	if len(args) == 0 {
		return fail(env, usageError{"подкоманда не указана\n" + usageText})
	}
	if strings.HasPrefix(args[0], "-") && args[0] != "-h" && args[0] != "--help" {
		return fail(env, usageError{"флаги без подкоманды не поддерживаются\n" + usageText})
	}

	cmd, rest := args[0], args[1:]
	res, err := dispatch(ctx, cmd, rest)
	if err != nil {
		return fail(env, err)
	}
	if err := writeJSON(env.Stdout, res); err != nil {
		fmt.Fprintln(env.Stderr, "rulesd:", err)
		return exitError
	}
	return exitOK
}

// splitGlobal вытаскивает --json (всегда включён) и --root (только для тестов) из любого места.
func splitGlobal(args []string) (rest []string, root string, err error) {
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch {
		case a == "--json" || a == "-json":
		case a == "--root" || a == "-root":
			if i+1 >= len(args) {
				return nil, "", usageError{"--root требует значение"}
			}
			root = args[i+1]
			i++
		case strings.HasPrefix(a, "--root="):
			root = strings.TrimPrefix(a, "--root=")
		default:
			rest = append(rest, a)
		}
	}
	return rest, root, nil
}

func dispatch(ctx *Context, cmd string, args []string) (any, error) {
	switch cmd {
	case "version":
		return cmdVersion(ctx, args)
	case "rules":
		return dispatchRules(ctx, args)
	case "node":
		return dispatchNode(ctx, args)
	case "route":
		return cmdRoute(ctx, args)
	case "diff":
		return cmdDiff(ctx, args)
	case "apply":
		return cmdApply(ctx, args)
	case "history":
		return cmdHistory(ctx, args)
	case "rollback":
		return cmdRollback(ctx, args)
	case "operation":
		return cmdOperation(ctx, args)
	case "doctor":
		return cmdDoctor(ctx, args)
	case "link":
		return dispatchLink(ctx, args)
	case "status":
		return cmdStatus(ctx, args)
	case "install":
		return cmdInstall(ctx, args)
	case "uninstall":
		return cmdUninstall(ctx, args)
	case "secret":
		return dispatchSecret(ctx, args)
	case "help", "-h", "--help":
		return nil, usageError{usageText}
	}
	return nil, usageError{fmt.Sprintf("неизвестная команда %q\n%s", cmd, usageText)}
}

func dispatchRules(ctx *Context, args []string) (any, error) {
	if len(args) == 0 {
		return nil, usageError{"rules: нужна подкоманда (show, replace)"}
	}
	switch args[0] {
	case "show":
		return cmdRulesShow(ctx, args[1:])
	case "replace":
		return cmdRulesReplace(ctx, args[1:])
	}
	return nil, usageError{fmt.Sprintf("rules: неизвестная подкоманда %q", args[0])}
}

const usageText = `rulesd <команда> [--json]
  version
  node show | node set --file F [--if-revision REV]
  rules show | rules replace --file F --if-revision REV
  route HOST_OR_IP[:PORT]
  diff
  apply [--restart] [--operation-id OP]
  history
  rollback [--operation-id OP] ID
  operation OP
  doctor
  install --role ingress|egress --release-dir DIR [--socks-port N] [--rulesd-sha256 H --mihomo-sha256 H]
  uninstall [--purge]
  link keygen | link authorize --name N --public-key KEY | link revoke --name N
  link add --name N --host H --host-key-file F [...] | link remove --name N
  link order --group G --members A,B
  secret status | secret set --name PROXY_URL --file F | secret unset --name PROXY_URL
  status`

type errorBody struct {
	Error *apperr.Error `json:"error"`
}

func fail(env Env, err error) int {
	var u usageError
	if asUsage(err, &u) {
		fmt.Fprintln(env.Stderr, "rulesd:", u.msg)
		_ = writeJSON(env.Stdout, errorBody{apperr.New(apperr.Validation, u.msg)})
		return exitUsage
	}
	_ = writeJSON(env.Stdout, errorBody{apperr.From(err)})
	return exitError
}

func asUsage(err error, u *usageError) bool {
	v, ok := err.(usageError)
	if ok {
		*u = v
	}
	return ok
}

func writeJSON(w io.Writer, v any) error {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	enc.SetEscapeHTML(false)
	return enc.Encode(v)
}
