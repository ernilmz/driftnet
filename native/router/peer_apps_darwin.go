package main

import (
	"errors"
	"net"
	"os/user"
	"path/filepath"
	"regexp"
)

func peerAppPatterns(_ net.Conn, owner string, apps []App) ([]string, error) {
	if len(apps) > 128 {
		return nil, errors.New("Too many selected applications")
	}
	var exact []App
	var family []string
	for _, app := range apps {
		if app.Family != "discord" {
			exact = append(exact, app)
			continue
		}
		account, err := user.LookupId(owner)
		if err != nil {
			return nil, err
		}
		root := filepath.Join(account.HomeDir, "Library", "Application Support", "discord")
		if app.Bundle || !filepath.IsAbs(root) || app.Path != root {
			return nil, errors.New("Invalid macOS Discord installation root")
		}
		// Match the executable path reported by the kernel. The rule also
		// covers new version folders created while the lease is active.
		family = append(family, "^"+regexp.QuoteMeta(root+"/")+
			`app-[0-9]+(?:\.[0-9]+)*/Discord\.app/Contents/.*$`)
	}
	patterns, err := appPatterns(exact)
	if err != nil {
		return nil, err
	}
	return append(patterns, family...), nil
}
