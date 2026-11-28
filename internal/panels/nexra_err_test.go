package panels

import (
	"strings"
	"testing"
)

func TestNotNexra(t *testing.T) {
	cf := resp{code: 522, body: []byte("<!DOCTYPE html><html><head><title>weare.nexradns.site | 522: Connection timed out</title></head><body>...</body></html>")}
	if got := notNexra(cf, "https://x/dashboard/login"); !strings.Contains(got, "HTTP 522") || !strings.Contains(got, "Connection timed out") || !strings.Contains(got, "down") {
		t.Fatalf("cloudflare page: %s", got)
	}
	spa := resp{code: 200, body: []byte("<html><head><title>Nexra</title></head></html>")}
	if got := notNexra(spa, "https://x/login"); !strings.Contains(got, "check the address") {
		t.Fatalf("wrong address: %s", got)
	}
	if got := notNexra(resp{code: 502}, "u"); !strings.Contains(got, "empty answer") {
		t.Fatalf("empty: %s", got)
	}
}
