package live

import (
	"context"
	"testing"

	"github.com/Pedro-Revez-Silva/shelfarr/apps/server/internal/livetest"
)

func TestCatalogueSearchMatchesNonASCIITitlesAndAuthorsInAnyLetterCase(t *testing.T) {
	path := livetest.Create(t)
	books := map[int64][2]string{
		1: {"Épée et plume", "Anon"},
		2: {"Notes", "Álvaro Øberg"},
		3: {"ΟΔΥΣΣΕΥΣ", "Ὅμηρος"},
		4: {"Die Straße", "Ann Petry"},
		5: {"100 Poems", "Plain"},
	}
	for id, book := range books {
		livetest.Exec(t, path, `INSERT INTO books (id, title, author, file_path, book_type) VALUES (?, ?, ?, '/library/book.epub', 0)`, id, book[0], book[1])
	}
	database := open(t, path)
	for search, want := range map[string][]int64{
		"épée":     {1},
		"ÉPÉE":     {1},
		"ÁLVARO":   {2},
		"øberg":    {2},
		"οδυσσευς": {3},
		"Οδυσσεύς": {},
		"STRASSE":  {4},
		"100%":     {},
	} {
		rows, err := database.Catalogue(context.Background(), CatalogueQuery{UserID: 1, Types: []int{0}, Search: search, Limit: 10})
		if err != nil {
			t.Fatalf("%s: %v", search, err)
		}
		found := []int64{}
		for _, row := range rows {
			found = append(found, row.Book.ID)
		}
		if len(found) != len(want) || (len(want) == 1 && found[0] != want[0]) {
			t.Fatalf("%q found %v, want %v", search, found, want)
		}
	}
}
