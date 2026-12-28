package main

import (
	"os"
	"path/filepath"
	"testing"
)

// Секция без ключа: обычно её сайты идут напрямую, с отметкой «Никогда напрямую» не открываются
func TestStrictWithoutKey(t *testing.T) {
	d := t.TempDir()
	conf := filepath.Join(d, "podkop")
	os.WriteFile(conf, []byte("config settings 'settings'\nconfig section 'work'\n\toption connection_type 'proxy'\n\toption user_domain_list_type 'text'\n\toption user_domains_text 'a.example, b.example // c'\n"), 0600)
	strictDir = filepath.Join(d, "strict")
	os.Mkdir(strictDir, 0700)
	for _, strict := range []bool{false, true} {
		if strict {
			os.WriteFile(filepath.Join(strictDir, "work"), nil, 0600)
		}
		a := &app{}
		if err := a.load(conf); err != nil {
			t.Fatal(err)
		}
		a.build()
		for _, n := range []string{"a.example", "b.example"} {
			if s := a.dns.find(n); (s != nil) != strict {
				t.Errorf("strict=%v %s: %v", strict, n, s)
			} else if s != nil && s.current() != nil {
				t.Error("у секции без ключа нашёлся сервер")
			}
		}
	}
}
