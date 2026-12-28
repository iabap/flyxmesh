package main

import (
	"slices"
	"testing"
)

func TestHTTPSRefreshPreservesScopedSelectionAndFavorites(t *testing.T) {
	cfg := defaults()
	cfg.migrateSources("")
	cfg.Feeds = []Feed{{ID: "east"}}
	cfg.Profiles = []Profile{{ID: "manual", Name: "Manual", Host: "manual.test", Port: 443}}
	original := Profile{Name: "Tokyo", Host: "edge.test", Port: 443, Username: "old", Password: "secret"}
	other := Profile{Name: "Osaka", Host: "other.test", Port: 443}
	cfg.replaceHTTPSNodes("east", []Profile{other, original})
	cfg.switchSource("east")
	cfg.Active = cfg.Profiles[2].ID
	cfg.Profiles[2].IP = "192.0.2.1"
	oldID := cfg.Active
	cfg.switchSource("")
	before := sourceState{ActiveNode: oldID, Favorites: map[string][]string{"https": {oldID, "unavailable"}, "singbox": {oldID}}}
	cfg.SourceStates["east"] = before
	rotated := original
	rotated.Username = "new"
	cfg.replaceHTTPSNodes("east", []Profile{other, rotated, rotated})
	if len(cfg.Profiles) != 3 || cfg.Active != "manual" || cfg.Profiles[2].IP != "192.0.2.1" {
		t.Fatal("the background sync lost a pin, duplicated a node or switched the active source")
	}
	nextID := cfg.Profiles[2].ID
	updated := cfg.SourceStates["east"]
	if nextID == oldID || !slices.Equal(updated.Favorites["https"], []string{nextID, "unavailable"}) ||
		updated.Favorites["singbox"][0] != oldID || before.Favorites["https"][0] != oldID {
		t.Fatal("refresh should replace only the corresponding HTTPS favorite in the new snapshot")
	}
	cfg.switchSource("east")
	if cfg.Active != nextID {
		t.Fatal("dormant selection did not follow the rotated username")
	}
}

func TestAmbiguousHTTPSRefreshDoesNotGuessCredentials(t *testing.T) {
	cfg := defaults()
	cfg.migrateSources("")
	cfg.Feeds = []Feed{{ID: "s"}}
	cfg.switchSource("s")
	original := Profile{Name: "Tokyo", Host: "edge.test", Port: 443, Username: "a", Password: "test"}
	second, third := original, original
	second.Username = "b"
	third.Username = "c"
	cfg.replaceHTTPSNodes("s", []Profile{original})
	oldID := cfg.Active
	cfg.Profiles[0].IP = "192.0.2.1"
	cfg.replaceHTTPSNodes("s", []Profile{second, original})
	if cfg.Active != oldID || cfg.Profiles[0].IP != "" || cfg.Profiles[1].IP != "192.0.2.1" {
		t.Fatal("an extra account inherited the original pin or selection")
	}
	cfg.replaceHTTPSNodes("s", []Profile{third})
	if cfg.Profiles[0].IP != "" {
		t.Fatal("inherited a pin from ambiguous origins")
	}
	cfg.Profiles[0].IP = "192.0.2.1"
	cfg.replaceHTTPSNodes("s", []Profile{original, second})
	if cfg.Profiles[0].IP != "" || cfg.Profiles[1].IP != "" {
		t.Fatal("copied a pin to ambiguous targets")
	}
}
