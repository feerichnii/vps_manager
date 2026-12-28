package cli

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"time"
)

type versionResult struct {
	API       int    `json:"api"`
	Rulesd    string `json:"rulesd"`
	Mihomo    string `json:"mihomo"`
	Installed bool   `json:"installed"`
	Role      string `json:"role"`
	// Features — аддитивные возможности в рамках api: клиент включает их, только если сервер их назвал.
	Features []string `json:"features"`
	// RulesdSHA256 и MihomoSHA256 — digest фактически установленных бинарников (аддитивно).
	// Клиент по ним решает, что узел уже актуален, не скачивая mihomo. Пусто — файла нет.
	RulesdSHA256 string `json:"rulesd_sha256,omitempty"`
	MihomoSHA256 string `json:"mihomo_sha256,omitempty"`
}

var mihomoVer = regexp.MustCompile(`\bv\d+\.\d+\.\d+\S*`)

func cmdVersion(ctx *Context, _ []string) (any, error) {
	res := versionResult{API: APIVersion, Rulesd: ctx.Env.Version, Features: []string{featureOperationID}}
	if _, err := os.Lstat(ctx.Paths.Current()); err == nil {
		res.Installed = true
	}
	res.Mihomo = mihomoVersion(ctx.Paths.MihomoBin())
	res.Role = string(detectRole(ctx))
	res.RulesdSHA256, _ = fileSHA(filepath.Join(ctx.Paths.Current(), "rulesd"))
	res.MihomoSHA256, _ = fileSHA(ctx.Paths.MihomoBin())
	return res, nil
}

// mihomoVersion запускает `mihomo -v`; если бинаря нет или он не отвечает — пустая строка.
func mihomoVersion(bin string) string {
	if _, err := os.Stat(bin); err != nil {
		return ""
	}
	c, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	out, err := exec.CommandContext(c, bin, "-v").Output()
	if err != nil {
		return ""
	}
	return mihomoVer.FindString(string(out))
}
