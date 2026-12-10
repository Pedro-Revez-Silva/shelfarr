package media

import (
	"math"
	"strconv"
	"strings"
	"testing"
)

func TestRangesFollowTheRailsRules(t *testing.T) {
	const size = 100
	valid := map[string]Span{
		"bytes=0-0":                    {0, 0},
		"bytes=10-":                    {10, 99},
		"bytes=10-19":                  {10, 19},
		"bytes=-5":                     {95, 99},
		"bytes=-500":                   {0, 99},
		"bytes=90-9999999999999999999": {90, 99},
		"bytes=0-200":                  {0, 99},
		"bytes=99-99":                  {99, 99},
		"bytes=007-9":                  {7, 9},
	}
	for header, want := range valid {
		got, ok := ParseRange(header, size)
		if !ok || got != want {
			t.Errorf("%q: got %v %v, want %v", header, got, ok, want)
		}
	}
	invalid := []string{
		"", "bytes=", "bytes=-", "bytes=--1", "bytes=-0", "bytes=100-", "bytes=100-200", "bytes=9-3", "bytes=0-1,3-4",
		"BYTES=0-1", "bytes=a-b", "bytes=1-2x", "bytes= 1-2", "items=0-1", "bytes=-9999999999999999999999x", "bytes=9999999999999999999999-",
	}
	for _, header := range invalid {
		if got, ok := ParseRange(header, size); ok {
			t.Errorf("%q was accepted as %v", header, got)
		}
	}
	if _, ok := ParseRange("bytes=0-0", 0); ok {
		t.Error("a range of an empty file was accepted")
	}
	if got, ok := ParseRange("bytes=-9999999999999999999999", size); !ok || got != (Span{0, 99}) {
		t.Errorf("an oversized suffix: %v %v", got, ok)
	}
}

func TestContentDispositionMatchesRailsForAsciiAndUnicodeNames(t *testing.T) {
	cases := map[string]string{
		"plain.epub":          `inline; filename="plain.epub"; filename*=UTF-8''plain.epub`,
		"A Listening.mp3":     `inline; filename="A Listening.mp3"; filename*=UTF-8''A%20Listening.mp3`,
		"Café Ébène 日本語.epub": `inline; filename="Cafe Ebene %3F%3F%3F.epub"; filename*=UTF-8''Caf%C3%A9%20%C3%89b%C3%A8ne%20%E6%97%A5%E6%9C%AC%E8%AA%9E.epub`,
		`a"b;c.epub`:          `inline; filename="a%22b%3Bc.epub"; filename*=UTF-8''a%22b%3Bc.epub`,
		"a&b.epub":            `inline; filename="a%26b.epub"; filename*=UTF-8''a&b.epub`,
	}
	for name, want := range cases {
		if got := ContentDisposition("inline", name); got != want {
			t.Errorf("%q:\n got %s\nwant %s", name, got, want)
		}
	}
}

func FuzzParseRange(f *testing.F) {
	for _, header := range []string{"bytes=0-0", "bytes=-0", "bytes=-5", "bytes=-500", "bytes=10-", "bytes=10-19", "bytes=9-3", "bytes=0-1,3-4", "bytes=-9999999999999999999999", "bytes=", ""} {
		for _, size := range []int64{0, 1, 100, math.MaxInt64} {
			f.Add(header, size)
		}
	}
	f.Fuzz(func(t *testing.T, header string, size int64) {
		got, ok := ParseRange(header, size)
		if !ok {
			if got != (Span{}) {
				t.Fatalf("%q of %d was refused but answered %v", header, size, got)
			}
			if header == "bytes=0-0" && size > 0 {
				t.Fatalf("the first byte of %d was refused", size)
			}
			return
		}
		if size <= 0 || got.First < 0 || got.First > got.Last || got.Last >= size || got.Length() != got.Last-got.First+1 {
			t.Fatalf("%q of %d answered %v", header, size, got)
		}
		if header == "bytes=-0" {
			t.Fatalf("an empty suffix of %d was accepted as %v", size, got)
		}
		if header == "bytes=0-0" && got != (Span{0, 0}) {
			t.Fatalf("the first byte of %d answered %v", size, got)
		}
		if suffix, isSuffix := strings.CutPrefix(header, "bytes=-"); isSuffix {
			if got.Last != size-1 {
				t.Fatalf("suffix %q of %d does not end the file: %v", suffix, size, got)
			}
			if length, err := strconv.ParseInt(suffix, 10, 64); err == nil && length < size && got.Length() != length {
				t.Fatalf("suffix %q of %d answered %v", suffix, size, got)
			} else if (err != nil || length >= size) && got.First != 0 {
				t.Fatalf("an oversized suffix %q of %d did not clamp to the start: %v", suffix, size, got)
			}
		}
	})
}
