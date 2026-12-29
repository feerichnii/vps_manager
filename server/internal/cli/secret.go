package cli

import (
	"bytes"
	"errors"
	"os"
	"sort"
	"strconv"
	"strings"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/envfile"
	"github.com/feerichnii/vps_manager/server/internal/fsutil"
	"github.com/feerichnii/vps_manager/server/internal/paths"
	"github.com/feerichnii/vps_manager/server/internal/render"
)

// Секреты узла живут в /etc/selfvpn/env (0640 root:selfvpn). Через CLI можно менять только
// перечисленные здесь имена: MIHOMO_SECRET создаёт install, его не трогаем.
var secretNames = map[string]func(string) error{
	"PROXY_URL": func(v string) error {
		_, err := render.ParseProxyURL(v)
		return err
	},
}

type secretSetResult struct {
	Name    string `json:"name"`
	Changed bool   `json:"changed"`
	// Pending: значение попадёт в mihomo только после apply.
	Pending bool `json:"pending"`
}

type secretStatusResult struct {
	// Set — какие из управляемых имён заданы. Значения не выводятся никогда.
	Set map[string]bool `json:"set"`
}

func dispatchSecret(ctx *Context, args []string) (any, error) {
	if len(args) == 0 {
		return nil, usageError{"secret: нужна подкоманда (status, set, unset)"}
	}
	switch args[0] {
	case "status":
		return cmdSecretStatus(ctx, args[1:])
	case "set":
		return cmdSecretSet(ctx, args[1:])
	case "unset":
		return cmdSecretUnset(ctx, args[1:])
	}
	return nil, usageError{"secret: неизвестная подкоманда " + args[0]}
}

func cmdSecretStatus(ctx *Context, args []string) (any, error) {
	if len(args) != 0 {
		return nil, usageError{"secret status не принимает аргументов"}
	}
	if _, err := loadNode(ctx); err != nil {
		return nil, err
	}
	// Здесь отсутствие env допустимо: ни одна переменная честно не задана.
	m, err := ctx.env()
	if err != nil && apperr.From(err).Code != apperr.NotInstalled {
		return nil, err
	}
	res := secretStatusResult{Set: map[string]bool{}}
	for name := range secretNames {
		res.Set[name] = m[name] != ""
	}
	return res, nil
}

// cmdSecretSet: значение берётся только из файла (--file), чтобы не светиться в ps и истории shell.
// Файл удаляется после чтения: приложение кладёт его во временный каталог только для этого вызова.
func cmdSecretSet(ctx *Context, args []string) (any, error) {
	fs := newFlags("secret set")
	name := fs.String("name", "", "имя переменной (PROXY_URL)")
	file := fs.String("file", "", "файл со значением; удаляется после чтения")
	keep := fs.Bool("keep-file", false, "не удалять --file (для ручного запуска)")
	if err := fs.Parse(args); err != nil || fs.NArg() != 0 || *name == "" || *file == "" {
		return nil, usageError{"secret set --name NAME --file F"}
	}
	validate, ok := secretNames[*name]
	if !ok {
		return nil, apperr.Newf(apperr.Validation, "переменную %q нельзя менять через secret (можно: %s)", *name, strings.Join(secretList(), ", "))
	}
	raw, err := os.ReadFile(*file)
	if !*keep {
		_ = os.Remove(*file)
	}
	if err != nil {
		return nil, apperr.Wrap(apperr.Validation, "не удалось прочитать --file", err)
	}
	value := strings.TrimSpace(string(raw))
	if value == "" {
		return nil, apperr.New(apperr.Validation, "пустое значение: для удаления используйте secret unset")
	}
	// Формат systemd EnvironmentFile: без пробелов, кавычек, обратных слэшей и переводов строки
	// значение читается одинаково и нами, и systemd. В URL такие символы и так кодируются через %.
	if strings.ContainsAny(value, " \t\r\n\"'\\") {
		return nil, apperr.New(apperr.Validation, "значение содержит пробел, кавычку, обратный слэш или перевод строки")
	}
	if err := validate(value); err != nil {
		// Текст ошибки ParseProxyURL не содержит самого URL (в нём пароль).
		return nil, apperr.Wrap(apperr.Validation, *name+" не принят", err)
	}
	unlock, err := ctx.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	if _, err := loadNode(ctx); err != nil {
		return nil, err
	}
	changed, err := ctx.writeEnvVar(*name, value)
	if err != nil {
		return nil, err
	}
	return secretSetResult{Name: *name, Changed: changed, Pending: secretPending(ctx)}, nil
}

func cmdSecretUnset(ctx *Context, args []string) (any, error) {
	fs := newFlags("secret unset")
	name := fs.String("name", "", "имя переменной (PROXY_URL)")
	if err := fs.Parse(args); err != nil || fs.NArg() != 0 || *name == "" {
		return nil, usageError{"secret unset --name NAME"}
	}
	if _, ok := secretNames[*name]; !ok {
		return nil, apperr.Newf(apperr.Validation, "переменную %q нельзя менять через secret (можно: %s)", *name, strings.Join(secretList(), ", "))
	}
	unlock, err := ctx.lock()
	if err != nil {
		return nil, err
	}
	defer unlock()
	if _, err := loadNode(ctx); err != nil {
		return nil, err
	}
	changed, err := ctx.writeEnvVar(*name, "")
	if err != nil {
		return nil, err
	}
	return secretSetResult{Name: *name, Changed: changed, Pending: secretPending(ctx)}, nil
}

func secretPending(c *Context) bool {
	cfg, err := os.ReadFile(c.Paths.Mihomo())
	if err != nil {
		return true
	}
	changed := c.secretChanged(cfg)
	return changed == nil || *changed
}

// writeEnvVar заменяет (или удаляет при пустом value) строку NAME=… в env, сохраняя остальные
// строки и комментарии как есть, и в той же атомарной записи увеличивает поколение секретов.
// Тот же value — ничего не пишется, поколение не растёт. Права 0640, группа selfvpn.
func (c *Context) writeEnvVar(name, value string) (bool, error) {
	path := c.Paths.Env()
	cur, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return false, apperr.Newf(apperr.NotInstalled, "нет %s: повторите install", c.show(path))
	}
	if err != nil {
		return false, apperr.Wrap(apperr.Permission, "не удалось прочитать env", err)
	}
	vars, err := envfile.ParseStrict(string(cur))
	if err != nil {
		return false, apperr.Wrap(apperr.Validation, c.show(path)+" повреждён, правка отменена", err)
	}
	if vars[name] == value {
		return false, nil
	}
	out := setEnvLines(cur, envVar{name, value}, envVar{render.SecretsGenerationEnv, nextGeneration(vars)})
	if err := fsutil.WriteFileAtomic(path, out, 0o640, paths.ServiceUser); err != nil {
		return false, apperr.Wrap(apperr.Permission, "не удалось записать env", err)
	}
	c.envFile = nil
	return true, nil
}

type envVar struct{ name, value string }

// setEnvLines заменяет первую строку каждого NAME=… (дубликаты выбрасывает, пустое значение удаляет
// строку), недостающие дописывает в конец. Остальные строки и комментарии остаются как есть.
func setEnvLines(cur []byte, vars ...envVar) []byte {
	want := map[string]string{}
	for _, v := range vars {
		want[v.name] = v.value
	}
	found := map[string]bool{}
	var out bytes.Buffer
	for _, line := range strings.SplitAfter(string(cur), "\n") {
		if line == "" {
			continue
		}
		k, _, ok := strings.Cut(strings.TrimPrefix(strings.TrimSpace(line), "export "), "=")
		name := strings.TrimSpace(k)
		if value, managed := want[name]; ok && managed {
			if !found[name] && value != "" {
				out.WriteString(name + "=" + value + "\n")
			}
			found[name] = true
			continue
		}
		out.WriteString(line)
		if !strings.HasSuffix(line, "\n") {
			out.WriteByte('\n')
		}
	}
	for _, v := range vars {
		if !found[v.name] && v.value != "" {
			out.WriteString(v.name + "=" + v.value + "\n")
		}
	}
	return out.Bytes()
}

// nextGeneration — следующее поколение секретов. Счётчик, а не хеш: о значениях он ничего не говорит.
func nextGeneration(vars map[string]string) string {
	n, err := strconv.ParseUint(vars[render.SecretsGenerationEnv], 10, 63)
	if err != nil {
		n = 0
	}
	return strconv.FormatUint(n+1, 10)
}

// ensureSecretsGeneration: у env узла, поставленного до поколений, его нет — назначается первое.
// Значения секретов не меняются. Пока apply не соберёт конфиг с этим поколением, secret_changed неизвестен.
func (c *Context) ensureSecretsGeneration() error {
	path := c.Paths.Env()
	cur, err := os.ReadFile(path)
	if err != nil {
		return apperr.Wrap(apperr.Permission, "не удалось прочитать env", err)
	}
	vars, err := envfile.ParseStrict(string(cur))
	if err != nil {
		return apperr.Wrap(apperr.Validation, c.show(path)+" повреждён", err)
	}
	if vars[render.SecretsGenerationEnv] != "" {
		return nil
	}
	out := setEnvLines(cur, envVar{render.SecretsGenerationEnv, nextGeneration(vars)})
	if err := fsutil.WriteFileAtomic(path, out, 0o640, paths.ServiceUser); err != nil {
		return apperr.Wrap(apperr.Permission, "не удалось записать env", err)
	}
	c.envFile = nil
	return nil
}

// secretChanged — изменились ли секреты env после последнего применённого конфига. nil — неизвестно:
// конфиг собран до меток поколения, в env поколения нет или env не читается. Неизвестно — не «нет».
func (c *Context) secretChanged(cfg []byte) *bool {
	applied := render.SecretsGeneration(cfg)
	if applied == "" {
		return nil
	}
	env, err := c.env()
	if err != nil || env[render.SecretsGenerationEnv] == "" {
		return nil
	}
	changed := env[render.SecretsGenerationEnv] != applied
	return &changed
}

func secretList() []string {
	out := make([]string, 0, len(secretNames))
	for k := range secretNames {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}
