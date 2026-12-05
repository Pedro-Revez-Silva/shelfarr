package admission

import (
	"slices"
	"testing"

	"github.com/Pedro-Revez-Silva/shelfarr/apps/server/internal/railsschema"
)

func TestRequestAdmissionAcceptsTheCheckoutRailsSchemaRevision(t *testing.T) {
	if revision := railsschema.CheckoutRevision(t); !slices.Contains(SupportedRevisions, revision) {
		t.Fatalf("db/schema.rb is at %s; request admission accepts %v", revision, SupportedRevisions)
	}
}
