// Package rir turns public Regional Internet Registry "delegated-extended" statistics into a
// deterministic list of CIDR prefixes for one country. Only the registry's own allocation
// statistics are read; no third-party geolocation database is involved.
package rir

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"sort"
	"strconv"
	"strings"
)

// Range is a contiguous IPv4 range: Count addresses starting at Start.
type Range struct {
	Start uint32
	Count uint64
}

// ParseDelegated reads records `registry|cc|ipv4|start|count|date|status|...` for country cc whose
// status is allocated or assigned. Summary/header/comment lines and other types are ignored; a
// malformed IPv4 record of the wanted country is an error (fail closed, never a silently smaller list).
func ParseDelegated(r io.Reader, cc string) ([]Range, error) {
	var out []Range
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64*1024), 1<<20)
	line := 0
	for sc.Scan() {
		line++
		text := strings.TrimSpace(sc.Text())
		if text == "" || strings.HasPrefix(text, "#") {
			continue
		}
		f := strings.Split(text, "|")
		if len(f) < 3 || f[1] != cc || f[2] != "ipv4" {
			continue
		}
		if len(f) < 7 {
			return nil, fmt.Errorf("line %d: truncated %s ipv4 record", line, cc)
		}
		if f[6] != "allocated" && f[6] != "assigned" {
			continue
		}
		start, err := netip.ParseAddr(f[3])
		if err != nil || !start.Is4() {
			return nil, fmt.Errorf("line %d: bad IPv4 start %q", line, f[3])
		}
		count, err := strconv.ParseUint(f[4], 10, 64)
		if err != nil || count == 0 {
			return nil, fmt.Errorf("line %d: bad address count %q", line, f[4])
		}
		b := start.As4()
		s := uint32(b[0])<<24 | uint32(b[1])<<16 | uint32(b[2])<<8 | uint32(b[3])
		if uint64(s)+count > 1<<32 {
			return nil, fmt.Errorf("line %d: range runs past the end of the IPv4 space", line)
		}
		out = append(out, Range{Start: s, Count: count})
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	return out, nil
}

// Aggregate merges overlapping/adjacent ranges and returns the minimal list of CIDR prefixes,
// ascending. The result does not depend on the input order.
func Aggregate(ranges []Range) []netip.Prefix {
	if len(ranges) == 0 {
		return nil
	}
	rs := append([]Range(nil), ranges...)
	sort.Slice(rs, func(i, j int) bool {
		if rs[i].Start != rs[j].Start {
			return rs[i].Start < rs[j].Start
		}
		return rs[i].Count < rs[j].Count
	})
	type interval struct{ lo, hi uint64 } // inclusive
	var merged []interval
	for _, r := range rs {
		lo, hi := uint64(r.Start), uint64(r.Start)+r.Count-1
		if n := len(merged); n > 0 && lo <= merged[n-1].hi+1 {
			if hi > merged[n-1].hi {
				merged[n-1].hi = hi
			}
			continue
		}
		merged = append(merged, interval{lo, hi})
	}
	var out []netip.Prefix
	for _, iv := range merged {
		lo := iv.lo
		for lo <= iv.hi {
			size := uint64(1) << 32
			if lo != 0 {
				size = lo & -lo // largest block the alignment allows
			}
			for size > iv.hi-lo+1 {
				size >>= 1
			}
			bits := 32
			for s := size; s > 1; s >>= 1 {
				bits--
			}
			addr := netip.AddrFrom4([4]byte{byte(lo >> 24), byte(lo >> 16), byte(lo >> 8), byte(lo)})
			out = append(out, netip.PrefixFrom(addr, bits))
			lo += size
		}
	}
	return out
}

// SourceJSON renders the sing-box rule-set source (`sing-box rule-set compile`) with a stable layout.
func SourceJSON(prefixes []netip.Prefix) ([]byte, error) {
	if len(prefixes) == 0 {
		return nil, errors.New("refusing to write an empty rule-set")
	}
	cidrs := make([]string, len(prefixes))
	for i, p := range prefixes {
		cidrs[i] = p.String()
	}
	doc := struct {
		Version int `json:"version"`
		Rules   []struct {
			IPCIDR []string `json:"ip_cidr"`
		} `json:"rules"`
	}{Version: 3}
	doc.Rules = append(doc.Rules, struct {
		IPCIDR []string `json:"ip_cidr"`
	}{IPCIDR: cidrs})
	b, err := json.Marshal(doc)
	if err != nil {
		return nil, err
	}
	return append(b, '\n'), nil
}
