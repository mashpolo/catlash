package mobile

import (
	"encoding/json"
	"runtime/metrics"
)

// RuntimeMemoryJSON reports only process-wide Go allocation counters. Native and
// Swift allocations are outside these counters and must be sampled by the host.
func RuntimeMemoryJSON() string {
	samples := []metrics.Sample{
		{Name: "/memory/classes/heap/objects:bytes"},
		{Name: "/memory/classes/heap/unused:bytes"},
		{Name: "/memory/classes/heap/released:bytes"},
		{Name: "/memory/classes/heap/free:bytes"},
		{Name: "/memory/classes/heap/stacks:bytes"},
		{Name: "/memory/classes/total:bytes"},
		{Name: "/sched/goroutines:goroutines"},
		{Name: "/gc/cycles/total:gc-cycles"},
		{Name: "/gc/heap/goal:bytes"},
	}
	metrics.Read(samples)
	heapAlloc := samples[0].Value.Uint64()
	released := samples[2].Value.Uint64()
	sys := samples[5].Value.Uint64()
	data, _ := json.Marshal(map[string]uint64{
		"heapAlloc": heapAlloc, "heapInuse": heapAlloc + samples[1].Value.Uint64(),
		"heapIdle": released + samples[3].Value.Uint64(), "heapReleased": released,
		"stackInuse": samples[4].Value.Uint64(), "sys": sys, "runtimeBytes": sys - released,
		"goroutines": samples[6].Value.Uint64(), "numGC": samples[7].Value.Uint64(), "nextGC": samples[8].Value.Uint64(),
	})
	return string(data)
}
