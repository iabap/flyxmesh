package repo

import (
	"path/filepath"
	"testing"

	"go-backend/internal/store/model"
)

func TestRoutingBackupAndStaleRefresh(t *testing.T) {
	src, err := Open(filepath.Join(t.TempDir(), "source.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer src.Close()
	lib := model.RuleLibrary{Name: "gfw", URL: "https://example.org/rules", Format: "clash", Content: "test.example\n", Count: 1, LastFetch: 123}
	if err = src.SaveRuleLibrary(&lib); err != nil {
		t.Fatal(err)
	}
	p := model.RoutingProfile{Name: "A", Config: `{"mode":"gfw","gfwLibraryId":1}`}
	if err = src.SaveRoutingProfile(&p); err != nil {
		t.Fatal(err)
	}
	b, err := src.ExportPartial([]string{"inbounds"})
	if err != nil {
		t.Fatal(err)
	}
	dst, err := Open(filepath.Join(t.TempDir(), "dest.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer dst.Close()
	for i := 0; i < 2; i++ {
		if _, err := dst.Import(b, []string{"inbounds"}); err != nil {
			t.Fatal(err)
		}
		got, err := dst.RoutingProfile(p.ID)
		if err != nil || *got != p {
			t.Fatalf("profile %+v %v", got, err)
		}
		row, err := dst.RuleLibrary(lib.ID)
		if err != nil || *row != lib {
			t.Fatalf("snapshot %+v %v", row, err)
		}
	}
	old := lib
	old.Content = "bad.example"
	if err := dst.RefreshRuleLibrary(&old, 100); err == nil {
		t.Fatal("overwrote a newer revision")
	}
	if err := dst.DeleteRuleLibrary(old.ID); err != nil {
		t.Fatal(err)
	}
	if err := dst.RefreshRuleLibrary(&old, 123); err == nil {
		t.Fatal("resurrected a deleted source")
	}
}
