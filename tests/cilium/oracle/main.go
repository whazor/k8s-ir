// Only the upstream callbacks determine the expected result of each action.
package main

import (
	"encoding/json"
	"oracle/check"
	"os"
)

type probe struct {
	Src, Dst, Headers map[string]string
	Path, Method      string
	Expected          any
}

func main() {
	probes := map[string][]probe{}
	if err := json.NewDecoder(os.Stdin).Decode(&probes); err != nil {
		panic(err)
	}
	for name, actions := range probes {
		for i := range actions {
			p := &actions[i]
			labels := map[string]string{}
			for k, v := range p.Dst {
				labels[k] = v
			}
			for k, v := range p.Headers {
				labels[k] = v
			}
			a := check.Action{Src: check.Peer{Labels: p.Src}, Dst: check.Peer{Labels: labels, URL: p.Path}}
			out, in := expectations[name](&a)
			for _, r := range []check.Result{out, in} {
				if r.HTTP.Method != "" && r.HTTP.Method != p.Method {
					panic("wrong HTTP method")
				}
				switch r.Verdict {
				case "none":
					continue
				case "allow":
					if p.Expected == nil {
						p.Expected = 200
					}
				case "deny":
					p.Expected = "denied"
				case "http":
					p.Expected = 403
				default:
					panic("unsupported result")
				}
			}
			if p.Expected == nil {
				panic("no expected result")
			}
		}
	}
	if err := json.NewEncoder(os.Stdout).Encode(probes); err != nil {
		panic(err)
	}
}
