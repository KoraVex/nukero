// rir-geoip builds the sing-box rule-set source for one country from a RIR delegated-extended
// statistics file (plain, or .bz2 chosen by the file name).
//
//	rir-geoip -in delegated-ripencc-extended-YYYYMMDD.bz2 -cc RU -out geoip-ru.json
package main

import (
	"compress/bzip2"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"

	"nukero.local/geoip/internal/rir"
)

func main() {
	in := flag.String("in", "", "delegated-extended statistics file (.bz2 or plain)")
	cc := flag.String("cc", "RU", "ISO 3166 country code")
	out := flag.String("out", "", "sing-box rule-set source JSON to write")
	flag.Parse()
	if *in == "" || *out == "" {
		fmt.Fprintln(os.Stderr, "usage: rir-geoip -in <file> [-cc RU] -out <file.json>")
		os.Exit(2)
	}
	f, err := os.Open(*in)
	if err != nil {
		fmt.Fprintln(os.Stderr, "rir-geoip:", err)
		os.Exit(1)
	}
	defer f.Close()
	var r io.Reader = f
	if strings.HasSuffix(*in, ".bz2") {
		r = bzip2.NewReader(f)
	}
	ranges, err := rir.ParseDelegated(r, *cc)
	if err != nil {
		fmt.Fprintln(os.Stderr, "rir-geoip:", err)
		os.Exit(1)
	}
	prefixes := rir.Aggregate(ranges)
	data, err := rir.SourceJSON(prefixes)
	if err != nil {
		fmt.Fprintln(os.Stderr, "rir-geoip:", err)
		os.Exit(1)
	}
	if err := os.WriteFile(*out, data, 0o644); err != nil {
		fmt.Fprintln(os.Stderr, "rir-geoip:", err)
		os.Exit(1)
	}
	fmt.Printf("rir-geoip: %s: %d records -> %d prefixes\n", *cc, len(ranges), len(prefixes))
}
