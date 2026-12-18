package main

import (
	"encoding/base64"
	"strings"
	"testing"
)

func TestGenerateIndependentPassword(t *testing.T) {
	seen := make(map[string]bool)
	for i := 0; i < 32; i++ {
		password, err := GenerateIndependentPassword()
		if err != nil {
			t.Fatal(err)
		}
		if len(password) != 43 || strings.ContainsAny(password, "+/=\r\n") {
			t.Fatalf("unexpected password encoding shape: len=%d", len(password))
		}
		raw, err := base64.RawURLEncoding.DecodeString(password)
		if err != nil {
			t.Fatalf("password is not raw base64url: %v", err)
		}
		if len(raw) != 32 {
			t.Fatalf("password entropy bytes = %d, want 32", len(raw))
		}
		if seen[password] {
			t.Fatal("duplicate generated password")
		}
		seen[password] = true
	}
}
