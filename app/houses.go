package main

import "strings"

// Forever's auction houses: one per ruleset and side, with the same ids in every region.
// Blizzard's data calls them all "Alliance Auction House" and so on, so name them here.
// Mapping: us.forums.blizzard.com/en/blizzard/t/60822. Hardcore isn't in the data yet.
var knownHouses = []struct{ id, name string }{
	{"110", "PvP Alliance"}, {"113", "PvP Horde"}, {"116", "PvP Blackwater"},
	{"111", "PvE Alliance"}, {"114", "PvE Horde"}, {"117", "PvE Blackwater"},
	{"119", "RP Alliance"}, {"120", "RP Horde"}, {"121", "RP Blackwater"},
	{"123", "RP-PvP Alliance"}, {"124", "RP-PvP Horde"}, {"125", "RP-PvP Blackwater"},
}

// houseName turns an id into "US PvP Alliance"; fallback is used for ids we don't know.
func houseName(region, id, fallback string) string {
	for _, h := range knownHouses {
		if h.id == id {
			return strings.ToUpper(region) + " " + h.name
		}
	}
	return fallback
}

// defaultHouses is the list to offer before a feed was downloaded in this run.
func defaultHouses(region string) []HouseInfo {
	var out []HouseInfo
	for _, h := range knownHouses {
		out = append(out, HouseInfo{ID: h.id, Name: houseName(region, h.id, "")})
	}
	return out
}
