package main

import (
	"bufio"
	"fmt"
	"os"
	"sort"
	"strconv"
	"strings"
)

func luaStr(s string) string {
	r := strings.NewReplacer(`\`, `\\`, `"`, `\"`, "\n", " ", "\r", " ")
	return `"` + r.Replace(s) + `"`
}

func luaNum(f float64) string {
	if f == float64(int64(f)) {
		return strconv.FormatInt(int64(f), 10)
	}
	return strconv.FormatFloat(f, 'f', -1, 64)
}

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool {
		a, errA := strconv.ParseInt(keys[i], 10, 64)
		b, errB := strconv.ParseInt(keys[j], 10, 64)
		if errA == nil && errB == nil {
			return a < b
		}
		return keys[i] < keys[j]
	})
	return keys
}

func isNumericKey(k string) bool {
	_, err := strconv.ParseInt(k, 10, 64)
	return err == nil
}

// WriteSyncData writes Gilded/Data/SyncData.lua in the same format as gilded_sync.py.
// house = "all" or one auction house id.
func WriteSyncData(f *Feed, house, path string) error {
	tmp := path + ".tmp"
	file, err := os.Create(tmp)
	if err != nil {
		return err
	}
	w := bufio.NewWriterSize(file, 1<<20)
	p := func(format string, a ...any) { fmt.Fprintf(w, format, a...) }

	p("-- Written by the Gilded app. Do not edit; it is replaced on every sync.\n")
	p("GildedSyncData = {\n")
	p("  version = 1, time = %d, ruleset = %d, rulesetName = %s, source = \"app\",", f.Time, f.Ruleset, luaStr(f.RulesetName))
	if f.SalesSince > 0 {
		p(" salesSince = %d,", f.SalesSince)
	}
	if f.NamedSince > 0 {
		p(" namedSince = %d,", f.NamedSince)
	}
	p("\n")
	p("  houses = {\n")
	for _, hid := range sortedKeys(f.Houses) {
		if !isNumericKey(hid) || (house != "all" && house != "" && house != hid) {
			continue
		}
		h := f.Houses[hid]
		p("    [%s] = { name = %s, items = {\n", hid, luaStr(houseName(f.Region, hid, h.Name)))
		rows := func(items map[string][]float64) {
			for _, id := range sortedKeys(items) {
				if !isNumericKey(id) {
					continue
				}
				parts := make([]string, len(items[id]))
				for i, v := range items[id] {
					parts[i] = luaNum(v)
				}
				p("      [%s]={%s},\n", id, strings.Join(parts, ","))
			}
		}
		rows(h.Items)
		p("    }, named = {\n")
		rows(h.Named)
		p("    } },\n")
	}
	p("  },\n  vendorSell = {\n")
	for _, id := range sortedKeys(f.VendorSell) {
		if isNumericKey(id) && f.VendorSell[id] > 0 {
			p("    [%s]=%s,\n", id, luaNum(f.VendorSell[id]))
		}
	}
	p("  },\n  recipes = {\n")
	for _, id := range sortedKeys(f.Recipes) {
		if !isNumericKey(id) {
			continue
		}
		r := f.Recipes[id]
		parts := make([]string, len(r.R))
		for i, v := range r.R {
			parts[i] = luaNum(v)
		}
		oq := r.OQ
		if oq == 0 {
			oq = 1
		}
		p("    [%s]={n=%s,p=%s,o=%d,oq=%s,r={%s}},\n", id, luaStr(r.N), luaStr(r.P), r.O, luaNum(oq), strings.Join(parts, ","))
	}
	p("  },\n}\n")
	if err := w.Flush(); err != nil {
		file.Close()
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
