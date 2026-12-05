package railsschema

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

var definedVersion = regexp.MustCompile(`ActiveRecord::Schema\[[0-9.]+\]\.define\(version: ([0-9_]+)\)`)

func CheckoutRevision(t testing.TB) string {
	t.Helper()
	path, err := filepath.Abs(filepath.Join("..", "..", "..", "..", "db", "schema.rb"))
	if err != nil {
		t.Fatal(err)
	}
	schema, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read the checkout's Rails schema: %v", err)
	}
	match := definedVersion.FindSubmatch(schema)
	if match == nil {
		t.Fatalf("%s does not declare a schema version", path)
	}
	return strings.ReplaceAll(string(match[1]), "_", "")
}
