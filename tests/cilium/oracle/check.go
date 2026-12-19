// Minimum input surface for pure Cilium connectivity expectation callbacks.
// A transport drop appears as EPERM here instead of a curl timeout.
package check

type Peer struct {
	Labels map[string]string
	URL    string
}

func (p Peer) HasLabel(k, v string) bool { return p.Labels[k] == v }
func (p Peer) Port() int                 { return 8080 }
func (p Peer) Path() string              { return p.URL }

type Action struct {
	Src, Dst Peer
}

func (a *Action) Source() Peer      { return a.Src }
func (a *Action) Destination() Peer { return a.Dst }

type HTTP struct{ Method string }
type Result struct {
	Verdict string
	HTTP    HTTP
}

var (
	ResultOK                     = Result{Verdict: "allow"}
	ResultNone                   = Result{Verdict: "none"}
	ResultDropCurlHTTPError      = Result{Verdict: "http"}
	ResultDrop                   = Result{Verdict: "deny"}
	ResultDropCurlTimeout        = ResultDrop
	ResultDefaultDenyEgressDrop  = ResultDrop
	ResultDefaultDenyIngressDrop = ResultDrop
	ResultPolicyDenyEgressDrop   = ResultDrop
	ResultPolicyDenyIngressDrop  = ResultDrop
)
