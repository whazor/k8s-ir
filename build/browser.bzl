"""Playwright tests against a Service in a restored cluster."""

load("//build:state.bzl", "k8s_test")

def k8s_browser_test(name, parent, src, manifests, service, namespace = "default", **kwargs):
    """Create the workloads after restore and use the Service as Playwright's base URL."""
    k8s_test(
        name = name,
        parent = parent,
        src = Label("//build:browser.py"),
        data = manifests + [src, Label("@browser_tools//:playwright.sh")],
        args = [namespace, service] + ["$(location %s)" % f for f in [src] + manifests],
        **kwargs
    )
