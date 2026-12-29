// Package readiness доказывает, что mihomo после restart действительно работает с нашим конфигом:
// unit active с MainPID, SOCKS-порт слушает именно этот процесс, SOCKS5 отвечает, controller
// принимает секрет и сообщает тот же socks-port. Открытый TCP-порт сам по себе ничего не доказывает.
// Что доказать нельзя — Unknown, а не Healthy.
package readiness

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/feerichnii/vps_manager/server/internal/mihomoapi"
)

// State — значения runtime_state (api: 1). Unknown не выводится: клиент читает отсутствие как «неизвестно».
type State string

const (
	Healthy  State = "healthy"
	Starting State = "starting"
	Degraded State = "degraded" // трафик идёт, но не всё подтверждено (controller молчит)
	Down     State = "down"
	Unknown  State = ""
)

// Ready — состояние, при котором можно считать применение успешным.
func (s State) Ready() bool { return s == Healthy || s == Degraded }

// Spec — что именно должно работать.
type Spec struct {
	Unit             string
	SocksPort        int
	ControllerPort   int
	ControllerSecret string
	// ExpectedProxies и ExpectedRules — имена выходов/групп и число правил ожидаемого конфига.
	// Пусто/0 — проверяются только порт и секрет (старый вызывающий код).
	ExpectedProxies []string
	ExpectedRules   int
}

// Report — вердикт и первая причина, если не Healthy. Секретов в Problem нет.
type Report struct {
	State   State
	Problem string
	// TransportReady — трафик по SOCKS работает (unit + listener + handshake), даже если
	// loaded config пока не подтверждён controller'ом.
	TransportReady bool
	// ConfigVerified — controller подтвердил, что загружен ожидаемый config (port/secret).
	ConfigVerified bool
}

// IsTransportReady — совместимость: если старый код заполнил только State, считаем Degraded/Healthy
// как «транспорт работает».
func (r Report) IsTransportReady() bool {
	return r.TransportReady || r.State == Healthy || r.State == Degraded
}

// IsConfigVerified — совместимость: старый код без флага считает verified только Healthy.
func (r Report) IsConfigVerified() bool { return r.ConfigVerified || r.State == Healthy }

// Prober проверяет готовность; поля подменяют тесты.
type Prober struct {
	ProcRoot  string // обычно /proc
	Systemctl func(args ...string) ([]byte, error)
	// Step — срок одного сетевого шага; 0 — 1 с.
	Step time.Duration
}

func (p Prober) step() time.Duration {
	if p.Step > 0 {
		return p.Step
	}
	return time.Second
}

// Wait повторяет Check, пока узел не станет Healthy или не истечёт ctx; возвращает последний вердикт.
func (p Prober) Wait(ctx context.Context, s Spec) Report {
	for {
		r := p.Check(ctx, s)
		if r.State == Healthy {
			return r
		}
		select {
		case <-ctx.Done():
			return r
		case <-time.After(100 * time.Millisecond):
		}
	}
}

// Check — один проход всех проверок.
func (p Prober) Check(ctx context.Context, s Spec) Report {
	out, err := p.Systemctl("show", "-p", "ActiveState", "-p", "MainPID", s.Unit)
	if err != nil {
		return Report{State: Unknown, Problem: "systemctl show не ответил: " + firstLine(out, err)}
	}
	props := parseProps(out)
	switch st := props["ActiveState"]; st {
	case "active", "reloading":
	case "activating":
		return Report{State: Starting, Problem: "служба запускается"}
	case "":
		return Report{State: Unknown, Problem: "systemctl show не сообщил состояние службы"}
	default:
		return Report{State: Down, Problem: "служба " + st}
	}
	pid, _ := strconv.Atoi(props["MainPID"])
	if pid <= 0 {
		return Report{State: Down, Problem: "у службы нет основного процесса (MainPID)"}
	}

	ownershipUnknown := ""
	switch owned, err := p.listenerOwnedBy(pid, s.SocksPort); {
	case err != nil:
		ownershipUnknown = "не удалось проверить, кто слушает порт: " + err.Error()
	case owned == noListener:
		return Report{State: Down, Problem: fmt.Sprintf("порт %d не слушается", s.SocksPort)}
	case owned == foreign:
		return Report{State: Down, Problem: fmt.Sprintf("порт %d слушает не mihomo (не процесс %d)", s.SocksPort, pid)}
	}

	if err := socksHandshake(ctx, s.SocksPort, p.step()); err != nil {
		return Report{State: Down, Problem: "SOCKS5 на порту " + strconv.Itoa(s.SocksPort) + " не отвечает: " + err.Error()}
	}
	transportReady := true

	degraded := ""
	cctx, cancel := context.WithTimeout(ctx, p.step())
	client := &mihomoapi.Client{Port: s.ControllerPort, Secret: s.ControllerSecret}
	cfg, err := client.Configs(cctx)
	cancel()
	switch {
	case errors.Is(err, mihomoapi.ErrUnauthorized):
		return Report{State: Down, Problem: "controller отверг MIHOMO_SECRET: mihomo работает не с этим конфигом"}
	case err != nil:
		degraded = "controller не отвечает, загруженный конфиг не подтверждён: " + err.Error()
	case cfg.SocksPort != s.SocksPort && cfg.MixedPort != s.SocksPort:
		return Report{State: Down, Problem: fmt.Sprintf("mihomo загрузил конфиг с socks-port %d, ожидался %d", cfg.SocksPort, s.SocksPort)}
	default:
		// Порт и секрет совпадают и у прежнего набора правил: сверяем сами выходы и число правил.
		if problem, err := p.loadedSetMatches(ctx, client, s); err != nil {
			degraded = "controller не подтвердил загруженный набор: " + err.Error()
		} else if problem != "" {
			return Report{State: Down, Problem: problem, TransportReady: transportReady}
		}
	}

	switch {
	case ownershipUnknown != "":
		return Report{State: Unknown, Problem: ownershipUnknown, TransportReady: transportReady}
	case degraded != "":
		return Report{State: Degraded, Problem: degraded, TransportReady: transportReady}
	}
	return Report{State: Healthy, Problem: "", TransportReady: transportReady, ConfigVerified: true}
}

// loadedSetMatches сверяет выходы и число правил, загруженные в mihomo, с ожидаемыми.
// Пустое ожидание — проверка пропущена. problem — несовпадение; err — ответа нет.
func (p Prober) loadedSetMatches(ctx context.Context, client *mihomoapi.Client, s Spec) (string, error) {
	if len(s.ExpectedProxies) > 0 {
		cctx, cancel := context.WithTimeout(ctx, p.step())
		proxies, err := client.Proxies(cctx)
		cancel()
		if err != nil {
			return "", err
		}
		for _, name := range s.ExpectedProxies {
			if _, ok := proxies[name]; !ok {
				return fmt.Sprintf("mihomo работает без выхода %q: загружен другой конфиг", name), nil
			}
		}
	}
	if s.ExpectedRules > 0 {
		cctx, cancel := context.WithTimeout(ctx, p.step())
		n, err := client.RuleCount(cctx)
		cancel()
		if err != nil {
			return "", err
		}
		if n != s.ExpectedRules {
			return fmt.Sprintf("mihomo загрузил %d правил, в конфиге %d: загружен другой набор", n, s.ExpectedRules), nil
		}
	}
	return "", nil
}

// Running — служба запущена или запускается (ActiveState active/activating/reloading).
// Ошибка — состояние неизвестно.
func (p Prober) Running(unit string) (bool, error) {
	out, err := p.Systemctl("show", "-p", "ActiveState", unit)
	if err != nil {
		return false, errors.New("systemctl show не ответил: " + firstLine(out, err))
	}
	switch st := parseProps(out)["ActiveState"]; st {
	case "active", "activating", "reloading":
		return true, nil
	case "":
		return false, errors.New("systemctl show не сообщил состояние службы")
	default:
		return false, nil
	}
}

type ownership int

const (
	noListener ownership = iota
	foreign
	owned
)

// listenerOwnedBy: слушает ли порт (TCP, IPv4 или IPv6) сокет, открытый процессом pid.
// Ошибка — /proc недоступен, доказать нельзя.
func (p Prober) listenerOwnedBy(pid, port int) (ownership, error) {
	inodes := map[string]bool{}
	found := false
	for _, name := range []string{"tcp", "tcp6"} {
		f, err := os.Open(filepath.Join(p.ProcRoot, "net", name))
		if errors.Is(err, os.ErrNotExist) && name == "tcp6" {
			continue
		}
		if err != nil {
			return 0, err
		}
		found = true
		err = listeningInodes(f, port, inodes)
		f.Close()
		if err != nil {
			return 0, err
		}
	}
	if !found {
		return 0, errors.New("нет таблицы сокетов")
	}
	if len(inodes) == 0 {
		return noListener, nil
	}
	fdDir := filepath.Join(p.ProcRoot, strconv.Itoa(pid), "fd")
	entries, err := os.ReadDir(fdDir)
	if err != nil {
		return 0, err
	}
	for _, e := range entries {
		target, err := os.Readlink(filepath.Join(fdDir, e.Name()))
		if err != nil {
			continue
		}
		if strings.HasPrefix(target, "socket:[") && inodes[strings.TrimSuffix(strings.TrimPrefix(target, "socket:["), "]")] {
			return owned, nil
		}
	}
	return foreign, nil
}

// listeningInodes добавляет inode сокетов в состоянии LISTEN (0A) на порту port из /proc/net/tcp{,6}.
func listeningInodes(r io.Reader, port int, out map[string]bool) error {
	sc := bufio.NewScanner(r)
	first := true
	for sc.Scan() {
		if first {
			first = false
			continue
		}
		f := strings.Fields(sc.Text())
		if len(f) < 10 || f[3] != "0A" {
			continue
		}
		_, hexPort, ok := strings.Cut(f[1], ":")
		if !ok {
			continue
		}
		if p, err := strconv.ParseUint(hexPort, 16, 16); err == nil && int(p) == port {
			out[f[9]] = true
		}
	}
	return sc.Err()
}

// socksHandshake: приветствие SOCKS5 без аутентификации должно получить ответ 05 00.
func socksHandshake(ctx context.Context, port int, step time.Duration) error {
	d := net.Dialer{Timeout: step}
	c, err := d.DialContext(ctx, "tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)))
	if err != nil {
		return err
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(step))
	if _, err := c.Write([]byte{0x05, 0x01, 0x00}); err != nil {
		return err
	}
	reply := make([]byte, 2)
	if _, err := io.ReadFull(c, reply); err != nil {
		return err
	}
	if reply[0] != 0x05 || reply[1] != 0x00 {
		return fmt.Errorf("ответ %x вместо 0500", reply)
	}
	return nil
}

func parseProps(out []byte) map[string]string {
	m := map[string]string{}
	for _, line := range strings.Split(string(out), "\n") {
		if k, v, ok := strings.Cut(strings.TrimSpace(line), "="); ok {
			m[k] = v
		}
	}
	return m
}

func firstLine(out []byte, err error) string {
	if s := strings.TrimSpace(string(out)); s != "" {
		line, _, _ := strings.Cut(s, "\n")
		return line
	}
	return err.Error()
}
