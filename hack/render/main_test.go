package main

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// Each rule of the renderer that the chart relies on, with a case that the
// rule refuses and, where it matters, one that it accepts. Without these, a
// renderer that is less strict than Template Operator passes the chart tests.

const tmplHead = `apiVersion: templates.v2.stakater.com/v2alpha1
kind: Template
metadata: { name: t, namespace: platform }
spec:
  targetNamespaces: { explicit: { allow: { literal: ["*"] } } }
  parameters:
    - { name: locked, value: x, disableOverride: true }
    - { name: needed, required: true }
    - { name: count, type: number }
    - { name: list, type: array, value: [a] }
    - { name: plain }
  gotemplate: |
`

func write(t *testing.T, name, body string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func instance(params string) string {
	return `apiVersion: templates.v2.stakater.com/v2alpha1
kind: TemplateInstance
metadata: { name: i, namespace: team }
spec:
  templateRef: { name: t, namespace: platform }
  parameters: [` + params + `]
`
}

func renderPair(t *testing.T, gotemplate, params string) ([]byte, error) {
	t.Helper()
	tp := write(t, "t.yaml", tmplHead+"    "+strings.ReplaceAll(gotemplate, "\n", "\n    ")+"\n")
	ip := write(t, "i.yaml", instance(params))
	body, ctx, err := fromObjects(tp, ip, "", "", "")
	if err != nil {
		return nil, err
	}
	return renderBody(body, ctx)
}

const cm = `apiVersion: v1
kind: ConfigMap
metadata: { name: c }
data: { v: {{ .parameters.needed | quote }} }`

func TestParameters(t *testing.T) {
	for _, tc := range []struct {
		name, params, want string // want: "" renders, else a part of the error
	}{
		{"all set", `{ name: needed, value: "1" }`, ""},
		{"unknown parameter", `{ name: needed, value: "1" }, { name: colour, value: blue }`, "colour: the Template does not declare it"},
		{"disableOverride", `{ name: needed, value: "1" }, { name: locked, value: y }`, "locked: disableOverride"},
		{"required, not set", ``, "needed: required"},
		{"empty value", `{ name: needed, value: "" }`, `"needed": no value or valueFrom is set`},
		{"no value", `{ name: needed }`, `"needed": no value or valueFrom is set`},
		{"number, not a number", `{ name: needed, value: "1" }, { name: count, value: abc }`, "count:"},
		{"number", `{ name: needed, value: "1" }, { name: count, value: "12" }`, ""},
		{"array as text", `{ name: needed, value: "1" }, { name: list, value: "a" }`, "expected array"},
		{"untyped text", `{ name: needed, value: "1" }, { name: plain, value: anything }`, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			_, err := renderPair(t, cm, tc.params)
			switch {
			case tc.want == "" && err != nil:
				t.Fatalf("want a render, got %v", err)
			case tc.want != "" && err == nil:
				t.Fatalf("want an error with %q, got a render", tc.want)
			case tc.want != "" && !strings.Contains(err.Error(), tc.want):
				t.Fatalf("want an error with %q, got %v", tc.want, err)
			}
		})
	}
}

func TestRender(t *testing.T) {
	for _, tc := range []struct {
		name, gotemplate, want string
	}{
		{"a missing key fails", "{{ .parameters.nope }}", "map has no entry for key"},
		{"env is removed", `{{ env "HOME" }}`, `function "env" not defined`},
		{"expandenv is removed", `{{ expandenv "$HOME" }}`, `function "expandenv" not defined`},
		{"getHostByName is removed", `{{ getHostByName "x" }}`, `function "getHostByName" not defined`},
		{"a document without kind fails", "apiVersion: v1\nmetadata: { name: c }", "Object 'Kind' is missing"},
		{"empty documents are skipped", "---\n---\n" + cm, ""},
		{"a number default becomes text", "{{ if kindIs \"string\" .parameters.count }}" + cm + "{{ end }}", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			out, err := renderBody(tc.gotemplate, map[string]any{
				"parameters": map[string]any{"needed": "1", "count": "0"},
				"instance":   map[string]any{"name": "i", "namespace": "team", "labels": map[string]string{}},
			})
			switch {
			case tc.want == "" && err != nil:
				t.Fatalf("want a render, got %v", err)
			case tc.want == "" && !strings.Contains(string(out), "kind: ConfigMap"):
				t.Fatalf("want the ConfigMap, got %q", out)
			case tc.want != "" && (err == nil || !strings.Contains(err.Error(), tc.want)):
				t.Fatalf("want an error with %q, got %v", tc.want, err)
			}
		})
	}
}

func TestPermitted(t *testing.T) {
	ns := write(t, "ns.yaml", `- metadata: { name: team, labels: { tenant: a } }
- metadata: { name: other }
`)
	for _, tc := range []struct {
		name, targets, ns string
		want              bool
	}{
		{"none set: only the Template's own namespace", ``, "platform", true},
		{"none set: another namespace", ``, "team", false},
		{"allow *", `{ explicit: { allow: { literal: ["*"] } } }`, "other", true},
		{"allow a list", `{ explicit: { allow: { literal: [team] } } }`, "other", false},
		{"deny a list", `{ explicit: { deny: { literal: [team] } } }`, "other", true},
		{"deny a list, the denied one", `{ explicit: { deny: { literal: [team] } } }`, "team", false},
		{"selector, matching", `{ selector: { matchExpressions: [{ key: tenant, operator: Exists }] } }`, "team", true},
		{"selector, not matching", `{ selector: { matchExpressions: [{ key: tenant, operator: Exists }] } }`, "other", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			body := "apiVersion: templates.v2.stakater.com/v2alpha1\nkind: Template\nmetadata: { name: t, namespace: platform }\nspec:\n"
			if tc.targets != "" {
				body += "  targetNamespaces: " + tc.targets + "\n"
			}
			var doc templateDoc
			if err := readYAML(write(t, "t.yaml", body), &doc); err != nil {
				t.Fatal(err)
			}
			got, err := permitted(doc, tc.ns, ns)
			if err != nil {
				t.Fatal(err)
			}
			if got != tc.want {
				t.Fatalf("permitted = %v, want %v", got, tc.want)
			}
		})
	}
	var doc templateDoc
	if err := readYAML(write(t, "t.yaml", "kind: Template\nmetadata: { name: t, namespace: platform }\nspec: { targetNamespaces: { selector: { matchLabels: { a: b } } } }\n"), &doc); err != nil {
		t.Fatal(err)
	}
	_, err := permitted(doc, "team", "")
	var bad errInput
	if !errors.As(err, &bad) {
		t.Fatalf("a selector without -namespaces: want an input error, got %v", err)
	}
}

// An objectFieldRef LIST with a namespaceSelector, read from -objects as
// Template Operator reads it: only the matched namespaces, sorted, .items
// only, and an instance that fails when no namespace matches.
func TestListBySelector(t *testing.T) {
	namespaces := write(t, "ns.yaml", `
- metadata: { name: b-ns, labels: { tenant: a } }
- metadata: { name: a-ns, labels: { tenant: a } }
- metadata: { name: other, labels: { tenant: b } }
`)
	objects := write(t, "objects.yaml", `
apiVersion: v1
kind: Service
metadata: { name: s2, namespace: b-ns }
---
apiVersion: v1
kind: Service
metadata: { name: s1, namespace: b-ns }
---
apiVersion: v1
kind: Service
metadata: { name: z, namespace: a-ns }
---
apiVersion: v1
kind: Service
metadata: { name: hidden, namespace: other }
---
apiVersion: v1
kind: ConfigMap
metadata: { name: notaservice, namespace: a-ns }
`)
	ref := func(extra string) string {
		return `{"objectFieldRef": {"apiVersion": "v1", "kind": "Service", "jsonPath": ".items"` + extra + `}}`
	}
	for _, tc := range []struct {
		name, valueFrom, want, err string
	}{
		{"matched namespaces, sorted", ref(`, "namespaceSelector": {"matchLabels": {"tenant": "a"}}`), "a-ns/z b-ns/s1 b-ns/s2", ""},
		{"no namespace matches: an empty list", ref(`, "namespaceSelector": {"matchLabels": {"tenant": "none"}}`), "", ""},
		{"with a labelSelector", ref(`, "namespaceSelector": {"matchLabels": {"tenant": "a"}}, "labelSelector": {"matchLabels": {"x": "y"}}`), "", "labelSelector"},
		{"empty selector", ref(`, "namespaceSelector": {}`), "", "non-empty"},
		{"with a name", ref(`, "name": "x", "namespaceSelector": {"matchLabels": {"tenant": "a"}}`), "", "LIST mode"},
		{"with a namespace", ref(`, "namespace": "a-ns", "namespaceSelector": {"matchLabels": {"tenant": "a"}}`), "", "mutually exclusive"},
		{"no selector", ref(``), "", "-resolved"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			v, err := listBySelector([]byte(tc.valueFrom), objects, namespaces)
			if tc.err != "" {
				if err == nil || !strings.Contains(err.Error(), tc.err) {
					t.Fatalf("got %v, want an error with %q", err, tc.err)
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			var got []string
			for _, o := range v.([]any) {
				m := o.(map[string]any)["metadata"].(map[string]any)
				got = append(got, m["namespace"].(string)+"/"+m["name"].(string))
			}
			if strings.Join(got, " ") != tc.want {
				t.Fatalf("got %q, want %q", strings.Join(got, " "), tc.want)
			}
		})
	}
	var bad errInput
	_, err := listBySelector([]byte(`{"objectFieldRef": {"apiVersion": "v1", "kind": "Service", "jsonPath": ".items[*].metadata.name", "namespaceSelector": {"matchLabels": {"tenant": "a"}}}}`), objects, namespaces)
	if !errors.As(err, &bad) {
		t.Fatalf("a JSONPath other than .items: got %v, want an input error", err)
	}
}
