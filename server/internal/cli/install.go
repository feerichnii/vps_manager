package cli

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/user"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/feerichnii/vps_manager/server/internal/apperr"
	"github.com/feerichnii/vps_manager/server/internal/apply"
	"github.com/feerichnii/vps_manager/server/internal/envfile"
	"github.com/feerichnii/vps_manager/server/internal/fsutil"
	"github.com/feerichnii/vps_manager/server/internal/node"
	"github.com/feerichnii/vps_manager/server/internal/paths"
	"github.com/feerichnii/vps_manager/server/internal/render"
	"github.com/feerichnii/vps_manager/server/internal/rules"
	"github.com/feerichnii/vps_manager/server/internal/system"
	"github.com/feerichnii/vps_manager/server/internal/units"
)

// keepReleases — сколько каталогов releases/ хранить (включая текущий).
const keepReleases = 3

type step struct {
	Name    string `json:"name"`
	Changed bool   `json:"changed"`
	Detail  string `json:"detail,omitempty"`
}

type installResult struct {
	Role    rules.Role `json:"role"`
	Release string     `json:"release"`
	Changed bool       `json:"changed"`
	Steps   []step     `json:"steps"`
}

type snapshotFile struct {
	path   string
	data   []byte
	mode   os.FileMode
	exists bool
	isDir  bool
	// uid/gid владельца: восстановленный файл должен остаться читаемым для selfvpn (root:selfvpn 0640).
	uid, gid int
	hasOwner bool
}

// installSnapshot — состояние до мутаций install: файлы, ссылки и служба. Перед изменением env, юнитов
// и бинарей записывается на диск (install-journal.json), чтобы обрыв install (kill, reboot) откатила следующая команда.
type installSnapshot struct {
	files []snapshotFile
	links []snapshotLink
	// служба mihomo до install
	unitEnabled bool
	unitActive  bool
	unitKnown   bool // состояние удалось прочитать; иначе runtime не восстанавливаем, а сообщаем
	unitAbsent  bool // файла юнита до install не было (первая установка)
}

type snapshotLink struct {
	path   string
	target string
	exists bool
}

type steps struct{ list []step }

func (s *steps) add(name string, changed bool, detail string) {
	s.list = append(s.list, step{name, changed, detail})
}

func (s *steps) changed() bool {
	for _, x := range s.list {
		if x.Changed {
			return true
		}
	}
	return false
}

// chownEnabled — менять владельцев можно только на настоящем сервере от root.
func (c *Context) chownEnabled() bool { return c.Paths.Root == "" && c.Env.euid() == 0 }

// ensureDir создаёт каталог с правами и владельцем; changed — если что-то пришлось менять.
func (c *Context) ensureDir(path string, mode os.FileMode, owner, group string) (bool, error) {
	changed := false
	fi, err := os.Stat(path)
	switch {
	case errors.Is(err, os.ErrNotExist):
		if err := os.MkdirAll(path, mode); err != nil {
			return false, apperr.Wrap(apperr.Permission, "не удалось создать "+c.show(path), err)
		}
		changed = true
		fi, err = os.Stat(path)
		if err != nil {
			return false, apperr.Wrap(apperr.Internal, "stat "+c.show(path), err)
		}
	case err != nil:
		return false, apperr.Wrap(apperr.Permission, "stat "+c.show(path), err)
	case !fi.IsDir():
		return false, apperr.Newf(apperr.Validation, "%s существует и не каталог", c.show(path))
	}
	if fi.Mode().Perm() != mode {
		if err := os.Chmod(path, mode); err != nil {
			return false, apperr.Wrap(apperr.Permission, "chmod "+c.show(path), err)
		}
		changed = true
	}
	if c.chownEnabled() {
		ch, err := chownIfNeeded(path, fi, owner, group)
		if err != nil {
			return false, err
		}
		changed = changed || ch
	}
	return changed, nil
}

func lookupIDs(owner, group string) (uid, gid int, err error) {
	u, err := user.Lookup(owner)
	if err != nil {
		return 0, 0, err
	}
	g, err := user.LookupGroup(group)
	if err != nil {
		return 0, 0, err
	}
	uid, _ = strconv.Atoi(u.Uid)
	gid, _ = strconv.Atoi(g.Gid)
	return uid, gid, nil
}

func chownIfNeeded(path string, fi os.FileInfo, owner, group string) (bool, error) {
	uid, gid, err := lookupIDs(owner, group)
	if err != nil {
		return false, apperr.Wrap(apperr.Internal, "не найден пользователь или группа "+owner+":"+group, err)
	}
	if st, ok := fi.Sys().(*syscall.Stat_t); ok && int(st.Uid) == uid && int(st.Gid) == gid {
		return false, nil
	}
	if err := os.Lchown(path, uid, gid); err != nil {
		return false, apperr.Wrap(apperr.Permission, "chown "+path, err)
	}
	return true, nil
}

func fileSHA(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.Copy(h, f); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// installFile копирует src в dst (через временный файл и rename); changed — если содержимое или права отличались.
func installFile(src, dst string, mode os.FileMode) (bool, error) {
	want, err := fileSHA(src)
	if err != nil {
		return false, err
	}
	if have, err := fileSHA(dst); err == nil && have == want {
		if fi, err := os.Stat(dst); err == nil && fi.Mode().Perm() == mode {
			return false, nil
		}
	}
	in, err := os.Open(src)
	if err != nil {
		return false, err
	}
	defer in.Close()
	tmp, err := os.CreateTemp(filepath.Dir(dst), ".tmp-*")
	if err != nil {
		return false, err
	}
	defer os.Remove(tmp.Name())
	if _, err := io.Copy(tmp, in); err != nil {
		tmp.Close()
		return false, err
	}
	if err := tmp.Chmod(mode); err != nil {
		tmp.Close()
		return false, err
	}
	if err := tmp.Close(); err != nil {
		return false, err
	}
	return true, os.Rename(tmp.Name(), dst)
}

// replaceSymlink атомарно направляет link на target; changed — если раньше он указывал не туда.
func replaceSymlink(link, target string) (bool, error) {
	if cur, err := os.Readlink(link); err == nil && cur == target {
		return false, nil
	}
	tmp := link + ".new"
	_ = os.Remove(tmp)
	if err := os.Symlink(target, tmp); err != nil {
		return false, err
	}
	if err := os.Rename(tmp, link); err != nil {
		os.Remove(tmp)
		return false, err
	}
	return true, nil
}

func writeIfChanged(path string, data []byte, mode os.FileMode) (bool, error) {
	if cur, err := os.ReadFile(path); err == nil && bytes.Equal(cur, data) {
		if fi, err := os.Stat(path); err == nil && fi.Mode().Perm() == mode {
			return false, nil
		}
	}
	return true, fsutil.WriteFileAtomic(path, data, mode, "")
}

func captureFile(path string) (snapshotFile, error) {
	fi, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return snapshotFile{path: path}, nil
	}
	if err != nil {
		return snapshotFile{}, err
	}
	if fi.IsDir() {
		return snapshotFile{path: path, exists: true, isDir: true, mode: fi.Mode().Perm()}, nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return snapshotFile{}, err
	}
	sf := snapshotFile{path: path, data: data, mode: fi.Mode().Perm(), exists: true}
	if st, ok := fi.Sys().(*syscall.Stat_t); ok {
		sf.uid, sf.gid, sf.hasOwner = int(st.Uid), int(st.Gid), true
	}
	return sf, nil
}

// captureLink: нет ссылки — так и запоминаем; любая другая ошибка (EACCES, не ссылка) — снимок невозможен.
func captureLink(path string) (snapshotLink, error) {
	target, err := os.Readlink(path)
	if errors.Is(err, os.ErrNotExist) {
		return snapshotLink{path: path}, nil
	}
	if err != nil {
		return snapshotLink{}, err
	}
	return snapshotLink{path: path, target: target, exists: true}, nil
}

func captureInstallSnapshot(fl *installFlags, p paths.Paths) (*installSnapshot, error) {
	s := &installSnapshot{}
	unitPath := filepath.Join(p.Systemd(), units.MihomoName)
	// mihomo.yaml нужен в снимке: после успешного apply и отказа enable его больше некому вернуть.
	files := []string{p.Env(), p.Node(), p.Rules(), p.Mihomo(), unitPath}
	if fl.role == rules.RoleIngress {
		files = append(files, filepath.Join(p.Systemd(), units.LinkName))
	}
	for _, path := range files {
		sf, err := captureFile(path)
		if err != nil {
			return nil, err
		}
		if path == unitPath && !sf.exists {
			s.unitAbsent = true
		}
		s.files = append(s.files, sf)
	}
	for _, path := range []string{p.Current(), p.BinLink()} {
		sl, err := captureLink(path)
		if err != nil {
			return nil, err
		}
		s.links = append(s.links, sl)
	}
	out, err := system.Systemctl("is-enabled", paths.MihomoUnit)
	state := strings.TrimSpace(string(out))
	// systemd 253+ отвечает на отсутствующий юнит "not-found", более старые — ошибкой "No such file or directory".
	missing := state == "not-found" || (s.unitAbsent && strings.Contains(state, "No such file or directory"))
	if err == nil || state == "disabled" || missing {
		s.unitEnabled = state == "enabled"
		s.unitActive = system.IsActive(paths.MihomoUnit)
		s.unitKnown = true
	}
	return s, nil
}

// restoreInstallSnapshot возвращает файлы с прежними правами и владельцем, ссылки, юниты (с daemon-reload)
// и службу: прежний бинарь перезапускается с прежним конфигом, если служба работала, иначе останавливается.
func (c *Context) restoreInstallSnapshot(s *installSnapshot, role rules.Role) error {
	var errs []error
	unitsTouched := false
	c.envFile = nil
	if s.unitAbsent && s.unitKnown && !s.unitActive {
		// Остановить и выключить службу нужно, пока её юнит ещё на месте: потом systemd его не найдёт.
		if _, err := os.Lstat(filepath.Join(c.Paths.Systemd(), units.MihomoName)); err == nil {
			if system.IsActive(paths.MihomoUnit) {
				if out, err := system.SystemctlTimeout(DefaultReloadTimeout, "stop", paths.MihomoUnit); err != nil {
					return fmt.Errorf("служба не остановлена: %s", system.Tail(out))
				}
			}
			if out, _ := system.Systemctl("is-enabled", paths.MihomoUnit); strings.TrimSpace(string(out)) == "enabled" {
				if out, err := system.Systemctl("disable", paths.MihomoUnit); err != nil {
					return fmt.Errorf("systemctl disable: %s", system.Tail(out))
				}
			}
		}
	}
	for _, sf := range s.files {
		if sf.isDir {
			continue
		}
		if filepath.Dir(sf.path) == c.Paths.Systemd() {
			unitsTouched = true
		}
		if sf.exists {
			if err := fsutil.WriteFileAtomic(sf.path, sf.data, sf.mode, ""); err != nil {
				errs = append(errs, fmt.Errorf("restore %s: %w", sf.path, err))
				continue
			}
			if sf.hasOwner && c.chownEnabled() {
				if err := os.Lchown(sf.path, sf.uid, sf.gid); err != nil {
					errs = append(errs, fmt.Errorf("chown %s: %w", sf.path, err))
				}
			}
			continue
		}
		if err := os.Remove(sf.path); err != nil && !errors.Is(err, os.ErrNotExist) {
			errs = append(errs, fmt.Errorf("remove %s: %w", sf.path, err))
		}
	}
	for _, sl := range s.links {
		if sl.exists {
			if _, err := replaceSymlink(sl.path, sl.target); err != nil {
				errs = append(errs, fmt.Errorf("restore link %s: %w", sl.path, err))
			}
			continue
		}
		if err := os.Remove(sl.path); err != nil && !errors.Is(err, os.ErrNotExist) {
			errs = append(errs, fmt.Errorf("remove link %s: %w", sl.path, err))
		}
	}
	if unitsTouched {
		if out, err := system.Systemctl("daemon-reload"); err != nil {
			errs = append(errs, fmt.Errorf("daemon-reload: %s", system.Tail(out)))
		}
	}
	if len(errs) == 0 {
		if err := c.restoreUnitState(s); err != nil {
			errs = append(errs, err)
		}
	}
	_ = role
	return errors.Join(errs...)
}

var releaseSafe = regexp.MustCompile(`[^A-Za-z0-9._-]+`)

type installFlags struct {
	role       rules.Role
	releaseDir string
	socksPort  int
	// rulesdSHA, mihomoSHA — ожидаемые digest распакованных бинарников; пусто — клиент их не прислал (старое приложение).
	rulesdSHA, mihomoSHA string
}

var sha256Hex = regexp.MustCompile(`^[0-9a-f]{64}$`)

func parseInstallFlags(args []string) (*installFlags, error) {
	fs := newFlags("install")
	role := fs.String("role", "", "ingress или egress")
	dir := fs.String("release-dir", "", "каталог с бинарями rulesd и mihomo")
	port := fs.Int("socks-port", 0, "SOCKS5-порт узла (по умолчанию 1080), только для нового node.yaml")
	rulesdSHA := fs.String("rulesd-sha256", "", "ожидаемый SHA-256 rulesd из --release-dir")
	mihomoSHA := fs.String("mihomo-sha256", "", "ожидаемый SHA-256 mihomo из --release-dir")
	if err := fs.Parse(args); err != nil || fs.NArg() != 0 || *role == "" || *dir == "" {
		return nil, usageError{"install --role ingress|egress --release-dir DIR [--socks-port N] [--rulesd-sha256 H --mihomo-sha256 H]"}
	}
	if (*rulesdSHA == "") != (*mihomoSHA == "") {
		return nil, apperr.New(apperr.Validation, "--rulesd-sha256 и --mihomo-sha256 задаются вместе")
	}
	for _, h := range []string{*rulesdSHA, *mihomoSHA} {
		if h != "" && !sha256Hex.MatchString(h) {
			return nil, apperr.Newf(apperr.Validation, "некорректный SHA-256 %q", h)
		}
	}
	r := rules.Role(*role)
	if r != rules.RoleIngress && r != rules.RoleEgress {
		return nil, apperr.Newf(apperr.Validation, "неизвестная роль %q: нужна ingress или egress", *role)
	}
	return &installFlags{role: r, releaseDir: *dir, socksPort: *port, rulesdSHA: *rulesdSHA, mihomoSHA: *mihomoSHA}, nil
}

// verifyRelease сверяет digest бинарников до их запуска: между загрузкой и install файл в staging мог быть подменён.
func verifyRelease(dir, rulesdSHA, mihomoSHA string) error {
	if rulesdSHA == "" {
		return nil
	}
	for _, want := range []struct{ name, sha string }{{"rulesd", rulesdSHA}, {"mihomo", mihomoSHA}} {
		got, err := fileSHA(filepath.Join(dir, want.name))
		if err != nil {
			return apperr.Wrap(apperr.Validation, "не удалось прочитать "+want.name+" из --release-dir", err)
		}
		if got != want.sha {
			return apperr.Newf(apperr.Validation, "SHA-256 %s не совпал с ожидаемым, бинарник не запускался", want.name)
		}
	}
	return nil
}

// checkRelease проверяет каталог релиза и возвращает имя релиза.
func (c *Context) checkRelease(dir string) (string, error) {
	rulesdBin := filepath.Join(dir, "rulesd")
	mihomoBin := filepath.Join(dir, "mihomo")
	for _, b := range []string{rulesdBin, mihomoBin} {
		fi, err := os.Stat(b)
		if err != nil || fi.IsDir() {
			return "", apperr.Newf(apperr.Validation, "в --release-dir нет файла %s", filepath.Base(b))
		}
	}
	out, err := system.Run(rulesdBin, "version", "--json")
	if err != nil {
		return "", apperr.New(apperr.Validation, "rulesd из --release-dir не запускается").WithDetail(system.Tail(out))
	}
	var v versionResult
	if err := json.Unmarshal(out, &v); err != nil {
		return "", apperr.New(apperr.Validation, "rulesd из --release-dir вернул не JSON").WithDetail(system.Tail(out))
	}
	if v.API != APIVersion {
		return "", apperr.Newf(apperr.APIMismatch, "rulesd из --release-dir говорит api %d, ожидался %d", v.API, APIVersion)
	}
	mv := mihomoVersion(mihomoBin)
	if mv == "" {
		return "", apperr.New(apperr.Validation, "mihomo из --release-dir не запускается (`mihomo -v`): проверьте архитектуру")
	}
	name := releaseSafe.ReplaceAllString(v.Rulesd+"_"+mv, "-")
	return name, nil
}

func (c *Context) portBusy(port int) bool {
	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), 300*time.Millisecond)
	if err != nil {
		return false
	}
	conn.Close()
	return true
}

func cmdInstall(ctx *Context, args []string) (any, error) {
	fl, err := parseInstallFlags(args)
	if err != nil {
		return nil, err
	}
	if ctx.Paths.Root == "" && ctx.Env.euid() != 0 {
		return nil, apperr.New(apperr.Permission, "install нужно запускать от root (sudo)")
	}
	p := ctx.Paths
	st := &steps{}

	// 1. проверки до любых изменений
	if err := verifyRelease(fl.releaseDir, fl.rulesdSHA, fl.mihomoSHA); err != nil {
		return nil, err
	}
	release, err := ctx.checkRelease(fl.releaseDir)
	if err != nil {
		return nil, err
	}
	if out, err := system.Run("systemctl", "--version"); err != nil {
		return nil, apperr.New(apperr.Validation, "systemd недоступен (systemctl --version)").WithDetail(system.Tail(out))
	}

	var existing *node.Node
	port := fl.socksPort
	if port == 0 {
		port = node.DefaultSocksPort
	}
	if !ctx.Env.SkipPortCheck && !system.IsActive(paths.MihomoUnit) && ctx.portBusy(port) {
		return nil, apperr.Newf(apperr.Validation, "порт 127.0.0.1:%d уже занят другой программой", port)
	}
	st.add("preflight", false, "release "+release)

	// 2. пользователь
	if _, err := system.Run("id", "-u", paths.ServiceUser); err != nil {
		out, err := system.Run("useradd", "--system", "--user-group", "--no-create-home",
			"--home-dir", paths.DefaultVar, "--shell", "/usr/sbin/nologin", paths.ServiceUser)
		if err != nil {
			return nil, apperr.New(apperr.Internal, "не удалось создать пользователя "+paths.ServiceUser).WithDetail(system.Tail(out))
		}
		st.add("user", true, "создан "+paths.ServiceUser)
	} else {
		st.add("user", false, "")
	}

	// 3. каталоги
	dirChanged := false
	dirs := []struct {
		path        string
		mode        os.FileMode
		owner, grp  string
		ingressOnly bool
	}{
		{p.Etc(), 0o750, "root", paths.ServiceUser, false},
		{p.History(), 0o750, "root", paths.ServiceUser, false},
		{p.Links(), 0o750, "root", paths.ServiceUser, false},
		{p.Lib(), 0o755, "root", "root", false},
		{p.Releases(), 0o755, "root", "root", false},
		{p.Var(), 0o700, paths.ServiceUser, paths.ServiceUser, false},
		{p.SSHDir(), 0o700, paths.ServiceUser, paths.ServiceUser, true},
		{p.Systemd(), 0o755, "root", "root", false},
	}
	for _, d := range dirs {
		if d.ingressOnly && fl.role != rules.RoleIngress {
			continue
		}
		ch, err := ctx.ensureDir(d.path, d.mode, d.owner, d.grp)
		if err != nil {
			return nil, err
		}
		dirChanged = dirChanged || ch
	}
	st.add("directories", dirChanged, "")

	unlock, err := ctx.lockForRepair()
	if err != nil {
		return nil, err
	}
	defer unlock()

	snap, err := captureInstallSnapshot(fl, p)
	if err != nil {
		return nil, apperr.Wrap(apperr.Permission, "не удалось снять snapshot install-состояния", err)
	}
	restoreOnErr := func(cause error, msg string) error {
		if rerr := ctx.restoreInstallSnapshot(snap, fl.role); rerr != nil {
			return apperr.New(apperr.RecoveryRequired, msg+", и rollback install-состояния не завершился").
				WithDetail(cause.Error() + "; rollback: " + rerr.Error())
		}
		if cerr := ctx.closeInstallJournal(); cerr != nil {
			return apperr.New(apperr.RecoveryRequired, msg+"; прежнее состояние возвращено, но журнал install не закрыт").
				WithDetail(cause.Error() + "; журнал: " + cerr.Error())
		}
		return cause
	}

	if n, err := node.Read(p.Node()); err == nil {
		existing = n
		if n.Role != fl.role {
			return nil, apperr.Newf(apperr.Validation, "узел уже установлен с ролью %s, а запрошена %s", n.Role, fl.role)
		}
		port = n.SocksPort
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, apperr.Wrap(apperr.Validation, "node.yaml не проходит проверку", err)
	}
	if existing != nil && fl.socksPort != 0 && fl.socksPort != existing.SocksPort {
		st.add("port", false, fmt.Sprintf("узел уже слушает %d; --socks-port %d не применён, порт меняется через node.yaml", existing.SocksPort, fl.socksPort))
	}
	if !ctx.Env.SkipPortCheck && !system.IsActive(paths.MihomoUnit) && ctx.portBusy(port) {
		return nil, apperr.Newf(apperr.Validation, "порт 127.0.0.1:%d уже занят другой программой", port)
	}
	// Журнал пишется после проверок и до первой записи файлов узла: отказ проверки не оставляет
	// install_pending, а обрыв после этой точки откатывается по снимку.
	if err := ctx.writeInstallJournal(snap, fl.role); err != nil {
		return nil, apperr.Wrap(apperr.Permission, "не удалось записать журнал install, ничего не изменено", err)
	}

	// 4. env
	ch, err := ensureEnv(ctx)
	if err != nil {
		return nil, restoreOnErr(err, "install не завершился")
	}
	st.add("env", ch, "")

	// 5. node.yaml и rules.yaml
	n := existing
	if n == nil {
		n = node.FromLegacy(fl.role, port, "")
		if fl.role == rules.RoleIngress {
			n.Outbounds = []node.Outbound{}
		}
		if err := n.Validate(); err != nil {
			return nil, restoreOnErr(apperr.Wrap(apperr.Validation, "node.yaml не проходит проверку", err), "install не завершился")
		}
		if err := node.Save(p.Node(), n); err != nil {
			return nil, restoreOnErr(apperr.Wrap(apperr.Permission, "не удалось записать node.yaml", err), "install не завершился")
		}
		st.add("node", true, "создан node.yaml")
	} else {
		st.add("node", false, "")
	}
	_, rulesErr := os.Stat(p.Rules())
	if _, err := rules.Load(p.Rules(), fl.role, n.Names(), n.DefaultOutbound()); err != nil {
		return nil, restoreOnErr(apperr.Wrap(apperr.Validation, "rules.yaml не проходит проверку", err), "install не завершился")
	}
	st.add("rules", rulesErr != nil, "")

	// 6. юниты
	unitsChanged := false
	toWrite := map[string][]byte{units.MihomoName: units.Mihomo}
	if fl.role == rules.RoleIngress {
		toWrite[units.LinkName] = units.Link
	}
	names := make([]string, 0, len(toWrite))
	for k := range toWrite {
		names = append(names, k)
	}
	sort.Strings(names)
	for _, name := range names {
		ch, err := writeIfChanged(filepath.Join(p.Systemd(), name), toWrite[name], 0o644)
		if err != nil {
			return nil, restoreOnErr(apperr.Wrap(apperr.Permission, "не удалось записать юнит "+name, err), "install не завершился")
		}
		unitsChanged = unitsChanged || ch
	}
	if unitsChanged {
		if out, err := system.Systemctl("daemon-reload"); err != nil {
			return nil, restoreOnErr(apperr.New(apperr.Internal, "systemctl daemon-reload не удался").WithDetail(system.Tail(out)), "install не завершился")
		}
	}
	st.add("units", unitsChanged, "")

	// 7. бинари релиза и переключение current. Каталог релиза неизменяем: та же версия с другими
	// байтами получает свой каталог, прежний остаётся пригодным для отката.
	relDir := filepath.Join(p.Releases(), release)
	if alt, err := immutableReleaseDir(relDir, fl.releaseDir); err != nil {
		return nil, restoreOnErr(apperr.Wrap(apperr.Permission, "не удалось сравнить релиз с установленным", err), "install не завершился")
	} else if alt != relDir {
		relDir = alt
		release = filepath.Base(alt)
	}
	relChanged := false
	if err := os.MkdirAll(relDir, 0o755); err != nil {
		return nil, restoreOnErr(apperr.Wrap(apperr.Permission, "не удалось создать каталог релиза", err), "install не завершился")
	}
	for _, b := range []string{"rulesd", "mihomo"} {
		ch, err := installFile(filepath.Join(fl.releaseDir, b), filepath.Join(relDir, b), 0o755)
		if err != nil {
			return nil, restoreOnErr(apperr.Wrap(apperr.Permission, "не удалось установить "+b, err), "install не завершился")
		}
		relChanged = relChanged || ch
	}
	switched, err := replaceSymlink(p.Current(), relDir)
	if err != nil {
		return nil, restoreOnErr(apperr.Wrap(apperr.Permission, "не удалось переключить current", err), "install не завершился")
	}
	if err := os.MkdirAll(filepath.Dir(p.BinLink()), 0o755); err != nil {
		return nil, restoreOnErr(apperr.Wrap(apperr.Permission, "не удалось создать каталог для rulesd", err), "install не завершился")
	}
	binLinked, err := replaceSymlink(p.BinLink(), filepath.Join(p.Current(), "rulesd"))
	if err != nil {
		return nil, restoreOnErr(apperr.Wrap(apperr.Permission, "не удалось поставить "+ctx.show(p.BinLink()), err), "install не завершился")
	}
	st.add("release", relChanged || switched || binLinked, release)

	// 8. применение конфигурации и запуск
	// Новый бинарь или юнит: тот же конфиг всё равно требует перезапуска, иначе работает старый mihomo.
	restart := relChanged || switched || unitsChanged
	needApply := restart || ctx.applyPending(n)
	if needApply {
		if _, err := applyLocked(ctx, restart); err != nil {
			e := apperr.From(err)
			if rerr := ctx.restoreInstallSnapshot(snap, fl.role); rerr != nil {
				return nil, apperr.New(apperr.RecoveryRequired, "обновление не удалось, и install-состояние не восстановлено").
					WithDetail(e.Code + ": " + e.Error() + "; rollback: " + rerr.Error())
			}
			if cerr := ctx.closeInstallJournal(); cerr != nil {
				return nil, apperr.Wrap(apperr.RecoveryRequired, "прежнее состояние возвращено, но журнал install не закрыт", cerr)
			}
			return nil, err
		}
	}
	st.add("apply", needApply, "")

	enabled := false
	if out, _ := system.Systemctl("is-enabled", paths.MihomoUnit); strings.TrimSpace(string(out)) == "enabled" {
		enabled = true
	}
	if out, err := system.Systemctl("enable", "--now", paths.MihomoUnit); err != nil {
		e := apperr.New(apperr.Internal, "systemctl enable --now не удался").WithDetail(system.Tail(out))
		if rerr := ctx.restoreInstallSnapshot(snap, fl.role); rerr != nil {
			return nil, apperr.New(apperr.RecoveryRequired, "служба не включилась, и install-состояние не восстановлено").
				WithDetail(e.Error() + "; восстановление: " + rerr.Error())
		}
		if cerr := ctx.closeInstallJournal(); cerr != nil {
			return nil, apperr.Wrap(apperr.RecoveryRequired, "прежнее состояние возвращено, но журнал install не закрыт", cerr)
		}
		return nil, e
	}
	st.add("enable", !enabled, "")

	if err := ctx.closeInstallJournal(); err != nil {
		return nil, apperr.Wrap(apperr.RecoveryRequired, "install завершён, но его журнал не закрыт: следующая команда откатила бы установку", err)
	}
	if switched {
		ctx.pruneReleases(relDir)
	}
	return installResult{Role: fl.role, Release: release, Changed: st.changed(), Steps: st.list}, nil
}

// immutableReleaseDir: если каталог релиза уже есть и его бинари отличаются от устанавливаемых,
// новый релиз получает каталог с суффиксом digest, а прежний не перезаписывается.
func immutableReleaseDir(relDir, srcDir string) (string, error) {
	if _, err := os.Stat(relDir); errors.Is(err, os.ErrNotExist) {
		return relDir, nil
	} else if err != nil {
		return "", err
	}
	same := true
	digest := ""
	for _, b := range []string{"rulesd", "mihomo"} {
		want, err := fileSHA(filepath.Join(srcDir, b))
		if err != nil {
			return "", err
		}
		digest += want
		have, err := fileSHA(filepath.Join(relDir, b))
		if err != nil || have != want {
			same = false
		}
	}
	if same {
		return relDir, nil
	}
	sum := sha256.Sum256([]byte(digest))
	return relDir + "-" + hex.EncodeToString(sum[:4]), nil
}

// restoreUnitState возвращает службу mihomo в состояние до install: прежний current уже на месте,
// поэтому перезапуск поднимает прежний бинарь с прежним конфигом и проверяет его готовность.
func (c *Context) restoreUnitState(s *installSnapshot) error {
	if !s.unitKnown {
		return errors.New("состояние службы до install неизвестно, runtime не восстановлен: проверьте systemctl status " + paths.MihomoUnit)
	}
	if s.unitAbsent && !s.unitActive {
		return nil // служба остановлена и выключена до удаления юнита
	}
	if !s.unitActive {
		if system.IsActive(paths.MihomoUnit) {
			if out, err := system.SystemctlTimeout(DefaultReloadTimeout, "stop", paths.MihomoUnit); err != nil {
				return fmt.Errorf("служба не остановлена: %s", system.Tail(out))
			}
		}
	} else {
		cfg, err := applyConfig(c)
		if err != nil {
			return err
		}
		conf, err := os.ReadFile(c.Paths.Mihomo())
		if err != nil {
			return err
		}
		rt, err := render.RuntimeOf(conf)
		if err != nil {
			return err
		}
		if out, err := cfg.Reload(); err != nil {
			return fmt.Errorf("прежний mihomo не перезапустился: %s", system.Tail(out))
		}
		timeout := cfg.ReadyTimeout
		if timeout <= 0 {
			timeout = apply.DefaultReadyWait
		}
		rctx, cancel := context.WithTimeout(context.Background(), timeout)
		defer cancel()
		r := cfg.Ready(rctx, rt.Spec())
		if !r.IsConfigVerified() {
			return fmt.Errorf("прежний mihomo не готов (%s): %s", r.State, r.Problem)
		}
	}
	verb := "disable"
	if s.unitEnabled {
		verb = "enable"
	}
	if out, err := system.Systemctl(verb, paths.MihomoUnit); err != nil {
		return fmt.Errorf("systemctl %s: %s", verb, system.Tail(out))
	}
	return nil
}

// applyPending — mihomo.yaml отсутствует или собран из других правил/узла.
func (c *Context) applyPending(n *node.Node) bool {
	cfg, err := os.ReadFile(c.Paths.Mihomo())
	if err != nil {
		return true
	}
	f, err := readRules(c, n)
	if err != nil {
		return true
	}
	gotRules, gotNode := render.Revisions(cfg)
	wantRules, err := rules.Revision(f)
	if err != nil {
		return true
	}
	wantNode, err := n.Revision()
	if err != nil {
		return true
	}
	return gotRules != wantRules || gotNode != wantNode
}

func (c *Context) pruneReleases(current string) {
	entries, err := os.ReadDir(c.Paths.Releases())
	if err != nil {
		return
	}
	type rel struct {
		path string
		mod  time.Time
	}
	var old []rel
	for _, e := range entries {
		full := filepath.Join(c.Paths.Releases(), e.Name())
		if !e.IsDir() || full == current {
			continue
		}
		if fi, err := e.Info(); err == nil {
			old = append(old, rel{full, fi.ModTime()})
		}
	}
	sort.Slice(old, func(i, j int) bool { return old[i].mod.After(old[j].mod) })
	for i := keepReleases - 1; i < len(old); i++ {
		_ = os.RemoveAll(old[i].path)
	}
}

// ensureEnv создаёт /etc/selfvpn/env с секретом контроллера или дописывает его, если секрета нет.
func ensureEnv(ctx *Context) (bool, error) {
	path := ctx.Paths.Env()
	cur, err := os.ReadFile(path)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return false, apperr.Wrap(apperr.Permission, "не удалось прочитать env", err)
	}
	vars, err := envfile.ParseStrict(string(cur))
	if err != nil {
		return false, apperr.Wrap(apperr.Validation, ctx.show(path)+" повреждён: исправьте вручную, install его не перезаписывает", err)
	}
	if vars["MIHOMO_SECRET"] != "" {
		if fi, err := os.Stat(path); err == nil && fi.Mode().Perm() != 0o640 {
			_ = os.Chmod(path, 0o640)
		}
		return false, nil
	}
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return false, apperr.Wrap(apperr.Internal, "нет источника случайных чисел", err)
	}
	data := setEnvLines(cur, envVar{"MIHOMO_SECRET", hex.EncodeToString(buf)}, envVar{render.SecretsGenerationEnv, nextGeneration(vars)})
	if err := fsutil.WriteFileAtomic(path, data, 0o640, paths.ServiceUser); err != nil {
		return false, apperr.Wrap(apperr.Permission, "не удалось записать env", err)
	}
	ctx.envFile = nil
	return true, nil
}
