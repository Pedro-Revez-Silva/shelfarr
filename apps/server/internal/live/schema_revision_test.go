package live

import (
	"slices"
	"testing"

	"github.com/Pedro-Revez-Silva/shelfarr/apps/server/internal/railsschema"
)

func TestStartupAcceptsTheCheckoutRailsSchemaRevision(t *testing.T) {
	if revision := railsschema.CheckoutRevision(t); !slices.Contains(SupportedRevisions, revision) {
		t.Fatalf("db/schema.rb is at %s; the Go runtime accepts %v", revision, SupportedRevisions)
	}
}
