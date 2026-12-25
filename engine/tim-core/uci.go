package main

// Чтение /etc/config/podkop. Формат UCI: config/option/list, значения в кавычках могут занимать несколько строк.

import (
	"os"
	"strings"
)

type uciSection struct {
	kind, name string
	opt        map[string][]string
}

func (u *uciSection) get(k, def string) string {
	if v := u.opt[k]; len(v) > 0 && v[0] != "" {
		return v[0]
	}
	return def
}

// Список или строка со значениями через пробел: podkop принимает оба вида
func (u *uciSection) list(k string) []string {
	var out []string
	for _, v := range u.opt[k] {
		out = append(out, strings.Fields(v)...)
	}
	return out
}

func uciParse(text string) []*uciSection {
	var secs []*uciSection
	var words []string
	flush := func() {
		if len(words) >= 2 && words[0] == "config" {
			s := &uciSection{kind: words[1], opt: map[string][]string{}}
			if len(words) > 2 {
				s.name = words[2]
			}
			secs = append(secs, s)
		} else if len(words) >= 3 && len(secs) > 0 {
			o := secs[len(secs)-1].opt
			if words[0] == "option" {
				o[words[1]] = []string{words[2]}
			} else if words[0] == "list" {
				o[words[1]] = append(o[words[1]], words[2])
			}
		}
		words = nil
	}
	var w strings.Builder
	in := false
	end := func() {
		if in {
			words = append(words, w.String())
			w.Reset()
			in = false
		}
	}
	for i := 0; i < len(text); i++ {
		switch c := text[i]; c {
		case ' ', '\t', '\r':
			end()
		case '\n', ';':
			end()
			flush()
		case '#':
			if in {
				w.WriteByte(c)
				break
			}
			for i+1 < len(text) && text[i+1] != '\n' {
				i++
			}
		case '\'':
			in = true
			for i++; i < len(text) && text[i] != '\''; i++ {
				w.WriteByte(text[i])
			}
		case '"':
			in = true
			for i++; i < len(text) && text[i] != '"'; i++ {
				if text[i] == '\\' && i+1 < len(text) {
					i++
				}
				w.WriteByte(text[i])
			}
		case '\\':
			in = true
			if i+1 < len(text) {
				i++
				if text[i] != '\n' {
					w.WriteByte(text[i])
				}
			}
		default:
			in = true
			w.WriteByte(c)
		}
	}
	end()
	flush()
	return secs
}

func uciLoad(file string) ([]*uciSection, error) {
	b, err := os.ReadFile(file)
	return uciParse(string(b)), err
}
