// Package system — вызовы внешних программ (systemctl, ssh-keygen и др.) с таймаутом.
// Программы ищутся через PATH: тесты подкладывают заглушки или подменяют runner.
package system

import (
	"context"
	"fmt"
	"os/exec"
	"strings"
	"time"
)

const defaultTimeout = 60 * time.Second

// Runner запускает программу и возвращает объединённый stdout+stderr.
type Runner func(ctx context.Context, name string, args ...string) ([]byte, error)

func execRunner(ctx context.Context, name string, args ...string) ([]byte, error) {
	return exec.CommandContext(ctx, name, args...).CombinedOutput()
}

// runner — точка подмены для тестов; в работе это exec.
var runner Runner = execRunner

// SetRunner подменяет запуск программ (только для тестов) и возвращает функцию восстановления.
func SetRunner(r Runner) (restore func()) {
	prev := runner
	runner = r
	return func() { runner = prev }
}

// Run запускает программу и возвращает объединённый stdout+stderr.
func Run(name string, args ...string) ([]byte, error) {
	return RunAs("", name, args...)
}

// RunAs запускает программу от имени пользователя (через runuser, если user непуст).
func RunAs(user, name string, args ...string) ([]byte, error) {
	if user != "" {
		args = append([]string{"-u", user, "--", name}, args...)
		name = "runuser"
	}
	return RunTimeout(defaultTimeout, name, args...)
}

// RunTimeout запускает программу со своим сроком; по его истечении процесс убивается
// и возвращается ошибка, для которой errors.Is(err, context.DeadlineExceeded).
func RunTimeout(timeout time.Duration, name string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	out, err := runner(ctx, name, args...)
	if err != nil && ctx.Err() == context.DeadlineExceeded {
		return out, fmt.Errorf("%s не завершился за %s: %w", name, timeout, context.DeadlineExceeded)
	}
	return out, err
}

// Systemctl запускает systemctl.
func Systemctl(args ...string) ([]byte, error) { return Run("systemctl", args...) }

// SystemctlTimeout — systemctl с отдельным сроком (restart не должен съедать весь бюджет операции).
func SystemctlTimeout(timeout time.Duration, args ...string) ([]byte, error) {
	return RunTimeout(timeout, "systemctl", args...)
}

// IsActive — unit активен (systemctl is-active).
func IsActive(unit string) bool {
	out, err := Systemctl("is-active", unit)
	return err == nil && strings.TrimSpace(string(out)) == "active"
}

// Tail укорачивает вывод программы до последних ~800 символов для сообщений об ошибках.
func Tail(b []byte) string {
	s := strings.TrimSpace(string(b))
	if len(s) > 800 {
		s = "..." + s[len(s)-800:]
	}
	return s
}
