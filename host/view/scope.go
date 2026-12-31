package main

// A scope limits a view to some top-level names, for a tree that is mostly private (~/.claude:
// guest/policy/claude-home.scope). Every other name does not exist, and none can be made.

import (
	"bufio"
	"os"
	"strings"
)

const readOnlySection = "[read-only]"

type Scope struct{ writable, readOnly [][]rune }

func ParseScope(lines []string) *Scope {
	s := &Scope{}
	names := &s.writable
	for _, raw := range lines {
		line := trim(strings.SplitN(raw, "#", 2)[0])
		switch line {
		case "":
		case readOnlySection:
			names = &s.readOnly
		default:
			*names = append(*names, []rune(line))
		}
	}
	return s
}

// LoadScope: a missing file is an error, never "no limit".
func LoadScope(path string) (*Scope, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	var lines []string
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		lines = append(lines, sc.Text())
	}
	return ParseScope(lines), sc.Err()
}

func matchesAny(name string, patterns [][]rune) bool {
	for _, p := range patterns {
		if fnmatch(name, p) {
			return true
		}
	}
	return false
}

func topName(rel string) string { return strings.SplitN(rel, "/", 2)[0] }

// hides: a nil scope hides nothing. The NFS client's own name for a file moved aside at the root
// passes, or replacing an open CLAUDE.md would fail; only this view makes one (sillyRename).
func (s *Scope) hides(rel string) bool {
	if s == nil || rel == "" || silly(rel) && !strings.Contains(rel, "/") {
		return false
	}
	top := topName(rel)
	return !matchesAny(top, s.writable) && !matchesAny(top, s.readOnly)
}

func (s *Scope) locks(rel string) bool {
	return s != nil && matchesAny(topName(rel), s.readOnly)
}
