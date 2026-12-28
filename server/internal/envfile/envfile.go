// Package envfile читает файл переменных в формате systemd EnvironmentFile (KEY=VALUE).
package envfile

import (
	"fmt"
	"os"
	"regexp"
	"strings"
)

var keyRE = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)

// SyntaxError — строка без «=» или с недопустимым именем. Содержимое строки не выводится:
// в нём может быть секрет.
type SyntaxError struct{ Line int }

func (e *SyntaxError) Error() string {
	return fmt.Sprintf("строка %d: ожидалось ИМЯ=значение", e.Line)
}

// Load строго читает файл: ошибки чтения и формата возвращаются. Отсутствие файла — тоже ошибка
// (errors.Is(err, os.ErrNotExist)): допустимо ли оно, решает вызывающий.
func Load(path string) (map[string]string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return ParseStrict(string(data))
}

// ParseStrict — как Parse, но непонятная строка — *SyntaxError, а не молча пропущенная переменная.
func ParseStrict(s string) (map[string]string, error) {
	out := map[string]string{}
	for i, line := range strings.Split(s, "\n") {
		k, v, skip, ok := parseLine(line)
		if skip {
			continue
		}
		if !ok {
			return nil, &SyntaxError{Line: i + 1}
		}
		out[k] = v
	}
	return out, nil
}

// Parse разбирает строки KEY=VALUE; пустые строки и # игнорируются, значение может быть в кавычках.
// Непонятные строки пропускаются — только для файлов, которые не несут секретов узла.
func Parse(s string) map[string]string {
	out := map[string]string{}
	for _, line := range strings.Split(s, "\n") {
		if k, v, skip, ok := parseLine(line); !skip && ok {
			out[k] = v
		}
	}
	return out
}

func parseLine(line string) (k, v string, skip, ok bool) {
	line = strings.TrimSpace(line)
	if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
		return "", "", true, false
	}
	line = strings.TrimPrefix(line, "export ")
	k, v, found := strings.Cut(line, "=")
	if !found {
		return "", "", false, false
	}
	k, v = strings.TrimSpace(k), strings.TrimSpace(v)
	if len(v) >= 2 && (v[0] == '"' && v[len(v)-1] == '"' || v[0] == '\'' && v[len(v)-1] == '\'') {
		v = v[1 : len(v)-1]
	}
	return k, v, false, keyRE.MatchString(k)
}

// Getter возвращает функцию поиска: сначала файл, затем окружение процесса.
func Getter(file map[string]string, fallback func(string) string) func(string) string {
	return func(k string) string {
		if v, ok := file[k]; ok {
			return v
		}
		if fallback != nil {
			return fallback(k)
		}
		return ""
	}
}
