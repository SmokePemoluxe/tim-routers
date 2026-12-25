package main

import (
	"slices"
	"testing"
)

func TestCompact(t *testing.T) {
	got := compact([]string{"10.1.2.0/24", "10.0.0.0/8", "1.1.1.1", "10.1.0.0/16", "1.1.1.1/32", "224.0.0.0/3", "11.0.0.0/8"})
	want := []string{"1.1.1.1/32", "10.0.0.0/8", "11.0.0.0/8", "224.0.0.0/3"}
	if !slices.Equal(got, want) {
		t.Fatal(got)
	}
}
