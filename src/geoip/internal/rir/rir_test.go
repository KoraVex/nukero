package rir

import (
	"math/rand"
	"net/netip"
	"reflect"
	"strings"
	"testing"
)

// Synthetic statistics file: documentation addresses only (RFC 5737), never real allocations.
const sample = `2|ripencc|1797375599|9|19700101|20261215|+0100
ripencc|*|ipv4|*|6|summary
ripencc|*|ipv6|*|1|summary
# a comment
ripencc|RU|ipv4|192.0.2.0|256|20120101|allocated|id-1
ripencc|RU|ipv4|192.0.3.0|256|20120101|assigned|id-2
ripencc|RU|ipv4|198.51.100.0|768|20130101|allocated|id-3
ripencc|RU|ipv4|203.0.113.0|256|20140101|available|
ripencc|RU|ipv4|203.0.114.0|256|20140101|reserved|
ripencc|PS|ipv4|203.0.115.0|256|20140101|allocated|id-4
ripencc|RU|ipv6|2001:db8::|32|20140101|allocated|id-5
ripencc|RU|asn|64496|1|20140101|allocated|id-6
`

func TestParseKeepsOnlyAllocatedAssignedRUIPv4(t *testing.T) {
	got, err := ParseDelegated(strings.NewReader(sample), "RU")
	if err != nil {
		t.Fatal(err)
	}
	want := []Range{
		{Start: 0xC0000200, Count: 256},
		{Start: 0xC0000300, Count: 256},
		{Start: 0xC6336400, Count: 768},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
}

func TestParseRejectsMalformedRecordsOfTheWantedCountry(t *testing.T) {
	bad := []string{
		"ripencc|RU|ipv4|192.0.2.0|abc|20120101|allocated|x\n",
		"ripencc|RU|ipv4|not-an-ip|256|20120101|allocated|x\n",
		"ripencc|RU|ipv4|192.0.2.0|0|20120101|allocated|x\n",
		"ripencc|RU|ipv4|255.255.255.0|512|20120101|allocated|x\n",              // runs past 255.255.255.255
		"ripencc|RU|ipv4|192.0.2.0|18446744073709551615|20120101|allocated|x\n", // addition would wrap uint64
		"ripencc|RU|ipv4|192.0.2.0\n",
	}
	for _, line := range bad {
		if _, err := ParseDelegated(strings.NewReader(line), "RU"); err == nil {
			t.Errorf("accepted malformed record %q", line)
		}
	}
	// A malformed record of ANOTHER country is not our business.
	if _, err := ParseDelegated(strings.NewReader("ripencc|PS|ipv4|oops|x|y|allocated|z\n"), "RU"); err != nil {
		t.Errorf("foreign-country garbage must be ignored: %v", err)
	}
}

func prefixes(t *testing.T, ranges []Range) []string {
	t.Helper()
	var out []string
	for _, p := range Aggregate(ranges) {
		out = append(out, p.String())
	}
	return out
}

func TestAggregateMergesAdjacentAndOverlappingAndSplitsUnaligned(t *testing.T) {
	got := prefixes(t, []Range{
		{Start: 0xC0000200, Count: 256}, // 192.0.2.0/24
		{Start: 0xC0000300, Count: 256}, // 192.0.3.0/24 -> merges into 192.0.2.0/23
		{Start: 0xC6336400, Count: 768}, // 198.51.100.0 + 768 = /23 + /24 ... see below
		{Start: 0xC6336400, Count: 256}, // overlap, must not duplicate
	})
	want := []string{"192.0.2.0/23", "198.51.100.0/23", "198.51.102.0/24"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
}

func TestAggregateHandlesUnalignedStartAndEdges(t *testing.T) {
	// 10 addresses starting at an odd offset: .1 (1), .2/31 (2), .4/30 (4), .8/31 (2) -> 192.0.2.1 .. 192.0.2.10
	got := prefixes(t, []Range{{Start: 0xC0000201, Count: 10}})
	want := []string{"192.0.2.1/32", "192.0.2.2/31", "192.0.2.4/30", "192.0.2.8/31", "192.0.2.10/32"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v want %v", got, want)
	}
	// Top of the address space.
	top := prefixes(t, []Range{{Start: 0xFFFFFF00, Count: 256}})
	if !reflect.DeepEqual(top, []string{"255.255.255.0/24"}) {
		t.Fatalf("got %v", top)
	}
	// Whole space in one range.
	all := Aggregate([]Range{{Start: 0, Count: 1 << 32}})
	if len(all) != 1 || all[0] != netip.MustParsePrefix("0.0.0.0/0") {
		t.Fatalf("got %v", all)
	}
	if len(Aggregate(nil)) != 0 {
		t.Fatal("empty input must give empty output")
	}
}

func TestAggregateIsDeterministicWhateverTheInputOrder(t *testing.T) {
	ranges := []Range{
		{Start: 0xC0000200, Count: 256}, {Start: 0xC0000300, Count: 256}, {Start: 0xC6336400, Count: 768},
		{Start: 0xCB007100, Count: 256}, {Start: 0xCB007200, Count: 512}, {Start: 0x01010101, Count: 3},
	}
	ref := Aggregate(append([]Range(nil), ranges...))
	r := rand.New(rand.NewSource(1))
	for i := 0; i < 50; i++ {
		shuffled := append([]Range(nil), ranges...)
		r.Shuffle(len(shuffled), func(a, b int) { shuffled[a], shuffled[b] = shuffled[b], shuffled[a] })
		if got := Aggregate(shuffled); !reflect.DeepEqual(got, ref) {
			t.Fatalf("order changed the result: %v vs %v", got, ref)
		}
	}
}

func TestSourceJSONIsStableAndSorted(t *testing.T) {
	ps := Aggregate([]Range{{Start: 0xC6336400, Count: 256}, {Start: 0xC0000200, Count: 256}})
	a, err := SourceJSON(ps)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := SourceJSON(ps)
	if string(a) != string(b) {
		t.Fatal("not stable")
	}
	want := `{"version":3,"rules":[{"ip_cidr":["192.0.2.0/24","198.51.100.0/24"]}]}` + "\n"
	if string(a) != want {
		t.Fatalf("got %q want %q", a, want)
	}
	if _, err := SourceJSON(nil); err == nil {
		t.Fatal("an empty rule-set must be refused")
	}
}
