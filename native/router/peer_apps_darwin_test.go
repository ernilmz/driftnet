package main

import (
	"os"
	"os/user"
	"path/filepath"
	"regexp"
	"strconv"
	"testing"
)

func TestMacDiscordFamilyIncludesNewVersionsAndHelpers(t *testing.T) {
	owner := strconv.Itoa(os.Getuid())
	account, err := user.LookupId(owner)
	if err != nil {
		t.Fatal(err)
	}
	root := filepath.Join(account.HomeDir, "Library", "Application Support", "discord")
	patterns, err := peerAppPatterns(nil, owner, []App{{Path: root, Family: "discord"}})
	if err != nil {
		t.Fatal(err)
	}
	if len(patterns) != 1 {
		t.Fatalf("expected one Discord family rule, got %v", patterns)
	}
	rule := regexp.MustCompile(patterns[0])
	for _, path := range []string{
		"app-0.0.425/Discord.app/Contents/MacOS/Discord",
		"app-0.0.426/Discord.app/Contents/MacOS/Discord",
		"app-0.0.426/Discord.app/Contents/Frameworks/Discord Helper.app/Contents/MacOS/Discord Helper",
	} {
		if !rule.MatchString(filepath.Join(root, path)) {
			t.Errorf("missed versioned Discord executable %s", path)
		}
	}
	for _, path := range []string{
		filepath.Join(root, "app-0.0.426/Other.app/Contents/MacOS/Other"),
		filepath.Join(root, "app-0.0.426/Discord.app.backup/Contents/MacOS/Discord"),
		filepath.Join(root, "app-latest/Discord.app/Contents/MacOS/Discord"),
		filepath.Join(root+"-other", "app-0.0.426/Discord.app/Contents/MacOS/Discord"),
	} {
		if rule.MatchString(path) {
			t.Errorf("selected unrelated executable %s", path)
		}
	}
	if _, err := peerAppPatterns(nil, owner, []App{{Path: t.TempDir(), Family: "discord"}}); err == nil {
		t.Fatal("accepted an installation root outside the authenticated user's Discord directory")
	}
}
