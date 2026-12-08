// Command render renders a gotemplate as Template Operator v2 does (story
// G.20): text/template with Sprig, the same three functions removed, and
// missingkey=error. It has two modes:
//
//	go run ./hack/render <gotemplate file> <context.yaml>
//
// renders a gotemplate with a context file that has "parameters" and
// "instance", as Template Operator builds it.
//
//	go run ./hack/render -template <Template.yaml> -instance <TemplateInstance.yaml> [-resolved <file.yaml>] [-namespaces <file.yaml>] [-objects <file.yaml>]
//
// renders a Template's gotemplate for one TemplateInstance, as Template
// Operator does:
//   - the instance's namespace must be one the Template's targetNamespaces
//     permit (internal/controller isNamespacePermitted): none set, only the
//     Template's own namespace; explicit allow or deny literals ("*" allows
//     all); or a label selector, matched against the namespace's labels from
//     the -namespaces file (a list of Namespace objects). A namespace not
//     permitted exits 3 and renders nothing;
//   - the parameters are merged as internal/pkg/params ResolveAllParameters
//     merges them: a parameter the Template does not declare, an override of
//     a disableOverride parameter and a missing required parameter are
//     errors; an instance's value must be non-empty text (an empty one is
//     "no value or valueFrom is set"); a valueFrom is read from the -resolved
//     file (parameters: name -> value), which stands in for the objects
//     Template Operator would read. Without a -resolved value, an
//     objectFieldRef LIST with a namespaceSelector is read from the -objects
//     file (a YAML stream of objects), as Template Operator reads it: the
//     objects of that apiVersion and kind in every namespace of -namespaces
//     whose labels match, sorted by namespace and name, with the JSONPath
//     .items only, and no labelSelector; a selector that matches nothing
//     gives an empty list (Template Operator 0213e7d). A default is decoded
//     from JSON (a
//     top-level number becomes its text); a parameter with no default gets
//     its type's empty value, unchecked; any other value is checked against
//     a declared type (array, object, number, bool, string; none: any);
//   - the output is decoded as Template Operator's parseManifests decodes it:
//     a document that is not an object with a kind fails the whole render.
//
// Exit codes: 0 rendered; 1 Template Operator would refuse the instance or
// fail its render (the reason is on stderr); 2 a bad input or flag; 3 the
// namespace is not permitted.
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"slices"
	"strconv"
	"strings"
	"text/template"

	"github.com/Masterminds/sprig/v3"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/labels"
	utilyaml "k8s.io/apimachinery/pkg/util/yaml"
	"sigs.k8s.io/yaml"
)

// notPermitted is the exit code for an instance in a namespace the
// Template's targetNamespaces do not permit: Template Operator renders nothing.
const notPermitted = 3

// badInput is the exit code for a file or flag error: nothing was tested.
const badInput = 2

// errInput marks an error in the renderer's own input, not one Template
// Operator would give.
type errInput struct{ error }

func inputErr(format string, a ...any) error { return errInput{fmt.Errorf(format, a...)} }

type paramDef struct {
	Name            string          `json:"name"`
	Value           json.RawMessage `json:"value,omitempty"`
	Type            string          `json:"type,omitempty"`
	Required        bool            `json:"required,omitempty"`
	DisableOverride bool            `json:"disableOverride,omitempty"`
}

type literals struct {
	Literal []string `json:"literal,omitempty"`
}

type templateDoc struct {
	Kind     string `json:"kind"`
	Metadata struct {
		Name      string `json:"name"`
		Namespace string `json:"namespace"`
	} `json:"metadata"`
	Spec struct {
		TargetNamespaces *struct {
			Explicit *struct {
				Allow *literals `json:"allow,omitempty"`
				Deny  *literals `json:"deny,omitempty"`
			} `json:"explicit,omitempty"`
			Selector *metav1.LabelSelector `json:"selector,omitempty"`
		} `json:"targetNamespaces,omitempty"`
		Parameters []paramDef `json:"parameters"`
		Gotemplate string     `json:"gotemplate"`
	} `json:"spec"`
}

type namespaceDoc struct {
	Metadata struct {
		Name   string            `json:"name"`
		Labels map[string]string `json:"labels"`
	} `json:"metadata"`
}

type instanceParam struct {
	Name      string          `json:"name"`
	Value     json.RawMessage `json:"value,omitempty"`
	ValueFrom json.RawMessage `json:"valueFrom,omitempty"`
}

type instanceDoc struct {
	Kind     string `json:"kind"`
	Metadata struct {
		Name      string            `json:"name"`
		Namespace string            `json:"namespace"`
		Labels    map[string]string `json:"labels"`
	} `json:"metadata"`
	Spec struct {
		Parameters []instanceParam `json:"parameters"`
	} `json:"spec"`
}

func main() {
	tmplFile := flag.String("template", "", "a file with one Template")
	instFile := flag.String("instance", "", "a file with one TemplateInstance")
	resolvedFile := flag.String("resolved", "", "the values of the instance's valueFrom parameters")
	namespacesFile := flag.String("namespaces", "", "a list of Namespace objects, for a Template's namespace selector")
	objectsFile := flag.String("objects", "", "cluster objects (a YAML stream), for an objectFieldRef LIST with a namespaceSelector")
	flag.Parse()

	var body string
	var ctx map[string]any
	switch {
	case *tmplFile != "" && *instFile != "" && flag.NArg() == 0:
		var err error
		body, ctx, err = fromObjects(*tmplFile, *instFile, *resolvedFile, *namespacesFile, *objectsFile)
		if err != nil {
			var np errNotPermitted
			if errors.As(err, &np) {
				fmt.Fprintln(os.Stderr, "render:", err)
				os.Exit(notPermitted)
			}
			var bad errInput
			if errors.As(err, &bad) {
				fmt.Fprintln(os.Stderr, "render: input:", err)
				os.Exit(badInput)
			}
			fail(err)
		}
	case *tmplFile == "" && *instFile == "" && flag.NArg() == 2:
		raw, err := os.ReadFile(flag.Arg(0))
		if err != nil {
			fmt.Fprintln(os.Stderr, "render: input:", err)
			os.Exit(badInput)
		}
		body = string(raw)
		ctx = map[string]any{}
		if err := readYAML(flag.Arg(1), &ctx); err != nil {
			fmt.Fprintln(os.Stderr, "render: input: context:", err)
			os.Exit(badInput)
		}
	default:
		fmt.Fprintln(os.Stderr, "usage: render <gotemplate file> <context.yaml>")
		fmt.Fprintln(os.Stderr, "       render -template <file> -instance <file> [-resolved <file>] [-namespaces <file>] [-objects <file>]")
		os.Exit(2)
	}

	out, err := renderBody(body, ctx)
	if err != nil {
		fail(err)
	}
	if _, err := os.Stdout.Write(out); err != nil {
		fail(err)
	}
}

// renderBody renders a gotemplate as Template Operator does, and decodes the
// result as it does.
func renderBody(body string, ctx map[string]any) ([]byte, error) {
	funcs := sprig.TxtFuncMap()
	delete(funcs, "env")
	delete(funcs, "expandenv")
	delete(funcs, "getHostByName")
	tmpl, err := template.New("template").Funcs(funcs).Option("missingkey=error").Parse(body)
	if err != nil {
		return nil, fmt.Errorf("parse: %w", err)
	}
	var out bytes.Buffer
	if err := tmpl.Execute(&out, ctx); err != nil {
		return nil, fmt.Errorf("execute: %w", err)
	}
	if err := parseManifests(bytes.NewReader(out.Bytes())); err != nil {
		return nil, err
	}
	return out.Bytes(), nil
}

// parseManifests decodes the output as Template Operator's parseManifests
// (internal/controller/templateinstance_controller.go) does.
func parseManifests(r io.Reader) error {
	dec := utilyaml.NewYAMLOrJSONDecoder(r, 4096)
	for {
		obj := &unstructured.Unstructured{}
		if err := dec.Decode(obj); err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return fmt.Errorf("failed to decode manifest: %w", err)
		}
	}
}

type errNotPermitted struct{ ns, template string }

func (e errNotPermitted) Error() string {
	return fmt.Sprintf("namespace %s is not permitted to instantiate Template %s", e.ns, e.template)
}

// permitted mirrors isNamespacePermitted.
func permitted(t templateDoc, ns, namespacesFile string) (bool, error) {
	tn := t.Spec.TargetNamespaces
	if tn == nil {
		return ns == t.Metadata.Namespace, nil
	}
	if e := tn.Explicit; e != nil {
		if e.Allow != nil && slices.Contains(e.Allow.Literal, "*") {
			return true, nil
		}
		switch {
		case e.Allow != nil:
			if slices.Contains(e.Allow.Literal, ns) {
				return true, nil
			}
		case e.Deny != nil:
			if !slices.Contains(e.Deny.Literal, ns) {
				return true, nil
			}
		default:
			return true, nil
		}
	}
	if tn.Selector == nil {
		return false, nil
	}
	if namespacesFile == "" {
		return false, inputErr("the Template selects namespaces by label: give -namespaces")
	}
	var list []namespaceDoc
	if err := readYAML(namespacesFile, &list); err != nil {
		return false, inputErr("namespaces: %w", err)
	}
	i := slices.IndexFunc(list, func(n namespaceDoc) bool { return n.Metadata.Name == ns })
	if i < 0 {
		return false, inputErr("namespace %s is not in -namespaces", ns)
	}
	sel, err := metav1.LabelSelectorAsSelector(tn.Selector)
	if err != nil {
		return false, inputErr("targetNamespaces selector: %w", err)
	}
	return sel.Matches(labels.Set(list[i].Metadata.Labels)), nil
}

func fromObjects(tmplFile, instFile, resolvedFile, namespacesFile, objectsFile string) (string, map[string]any, error) {
	var t templateDoc
	if err := readYAML(tmplFile, &t); err != nil {
		return "", nil, inputErr("template: %w", err)
	}
	if t.Kind != "Template" {
		return "", nil, inputErr("template: kind %q, want Template", t.Kind)
	}
	var in instanceDoc
	if err := readYAML(instFile, &in); err != nil {
		return "", nil, inputErr("instance: %w", err)
	}
	if in.Kind != "TemplateInstance" {
		return "", nil, inputErr("instance: kind %q, want TemplateInstance", in.Kind)
	}
	ok, err := permitted(t, in.Metadata.Namespace, namespacesFile)
	if err != nil {
		return "", nil, err
	}
	if !ok {
		return "", nil, errNotPermitted{in.Metadata.Namespace, t.Metadata.Namespace + "/" + t.Metadata.Name}
	}
	resolved := struct {
		Parameters map[string]json.RawMessage `json:"parameters"`
	}{}
	if resolvedFile != "" {
		if err := readYAML(resolvedFile, &resolved); err != nil {
			return "", nil, inputErr("resolved: %w", err)
		}
	}

	declared := map[string]paramDef{}
	for _, p := range t.Spec.Parameters {
		declared[p.Name] = p
	}
	overrides := map[string]instanceParam{}
	for _, p := range in.Spec.Parameters {
		if _, ok := declared[p.Name]; !ok {
			return "", nil, fmt.Errorf("parameter %s: the Template does not declare it", p.Name)
		}
		overrides[p.Name] = p
	}

	params := map[string]any{}
	for _, d := range t.Spec.Parameters {
		var value any
		hasValue := true
		if o, ok := overrides[d.Name]; ok {
			if d.DisableOverride {
				return "", nil, fmt.Errorf("parameter %s: disableOverride, the instance may not set it", d.Name)
			}
			switch {
			case len(o.ValueFrom) > 0:
				raw, ok := resolved.Parameters[d.Name]
				switch {
				case ok:
					if err := decode(raw, &value); err != nil {
						return "", nil, fmt.Errorf("parameter %s: %w", d.Name, err)
					}
				case objectsFile != "":
					v, err := listBySelector(o.ValueFrom, objectsFile, namespacesFile)
					if err != nil {
						return "", nil, fmt.Errorf("parameter %s: %w", d.Name, err)
					}
					value = v
				default:
					return "", nil, inputErr("parameter %s: valueFrom, and no value in -resolved", d.Name)
				}
			case len(o.Value) == 0:
				return "", nil, fmt.Errorf("parameter %q: no value or valueFrom is set", d.Name)
			default:
				var s string
				if err := json.Unmarshal(o.Value, &s); err != nil {
					return "", nil, fmt.Errorf("parameter %s: an instance's value must be text: %w", d.Name, err)
				}
				if s == "" {
					return "", nil, fmt.Errorf("parameter %q: no value or valueFrom is set", d.Name)
				}
				value = s
			}
		} else {
			if d.Required {
				return "", nil, fmt.Errorf("parameter %s: required, and the instance does not set it", d.Name)
			}
			if len(d.Value) > 0 && string(d.Value) != "null" {
				if err := decode(d.Value, &value); err != nil {
					return "", nil, fmt.Errorf("parameter %s: %w", d.Name, err)
				}
				if n, ok := value.(json.Number); ok {
					value = n.String()
				}
			} else {
				hasValue = false
				switch d.Type {
				case "array":
					value = []any{}
				case "object":
					value = map[string]any{}
				default:
					value = ""
				}
			}
		}
		if hasValue && d.Type != "" {
			if err := checkType(value, d.Type); err != nil {
				return "", nil, fmt.Errorf("parameter %s: %w", d.Name, err)
			}
		}
		params[d.Name] = value
	}

	instLabels := in.Metadata.Labels
	if instLabels == nil {
		instLabels = map[string]string{}
	}
	ctx := map[string]any{
		"parameters": params,
		"instance": map[string]any{
			"name":      in.Metadata.Name,
			"namespace": in.Metadata.Namespace,
			"labels":    instLabels,
		},
	}
	return t.Spec.Gotemplate, ctx, nil
}

// listBySelector reads an objectFieldRef LIST with a namespaceSelector from
// the objects file, as Template Operator's resolver lists it.
func listBySelector(valueFrom json.RawMessage, objectsFile, namespacesFile string) (any, error) {
	var vf struct {
		ObjectFieldRef *struct {
			APIVersion        string                `json:"apiVersion"`
			Kind              string                `json:"kind"`
			Name              string                `json:"name"`
			Namespace         string                `json:"namespace"`
			NamespaceSelector *metav1.LabelSelector `json:"namespaceSelector"`
			LabelSelector     *metav1.LabelSelector `json:"labelSelector"`
			JSONPath          string                `json:"jsonPath"`
		} `json:"objectFieldRef"`
	}
	if err := json.Unmarshal(valueFrom, &vf); err != nil {
		return nil, inputErr("valueFrom: %w", err)
	}
	ref := vf.ObjectFieldRef
	switch {
	case ref == nil || ref.NamespaceSelector == nil:
		return nil, inputErr("-objects reads only an objectFieldRef with a namespaceSelector; give the value in -resolved")
	case ref.Name != "":
		return nil, errors.New("namespaceSelector requires LIST mode (name must be empty)")
	case ref.Namespace != "":
		return nil, errors.New("namespace and namespaceSelector are mutually exclusive")
	case ref.JSONPath != ".items":
		return nil, inputErr("-objects reads only the JSONPath .items, not %q", ref.JSONPath)
	case ref.LabelSelector != nil:
		return nil, inputErr("-objects does not apply a labelSelector; give the value in -resolved")
	}
	if len(ref.NamespaceSelector.MatchLabels) == 0 && len(ref.NamespaceSelector.MatchExpressions) == 0 {
		return nil, errors.New("namespaceSelector must specify a non-empty matchLabels or matchExpressions")
	}
	sel, err := metav1.LabelSelectorAsSelector(ref.NamespaceSelector)
	if err != nil {
		return nil, fmt.Errorf("namespaceSelector: %w", err)
	}
	if namespacesFile == "" {
		return nil, inputErr("a namespaceSelector needs -namespaces")
	}
	var nsList []namespaceDoc
	if err := readYAML(namespacesFile, &nsList); err != nil {
		return nil, inputErr("namespaces: %w", err)
	}
	matched := map[string]bool{}
	for _, n := range nsList {
		if sel.Matches(labels.Set(n.Metadata.Labels)) {
			matched[n.Metadata.Name] = true
		}
	}
	if len(matched) == 0 {
		// Template Operator (from commit 0213e7d) resolves a LIST that matches
		// nothing to an empty list, before the JSONPath runs.
		return []any{}, nil
	}
	f, err := os.Open(objectsFile)
	if err != nil {
		return nil, inputErr("objects: %w", err)
	}
	defer f.Close()
	dec := utilyaml.NewYAMLOrJSONDecoder(f, 4096)
	var items []*unstructured.Unstructured
	for {
		var obj map[string]any
		if err := dec.Decode(&obj); err != nil {
			if errors.Is(err, io.EOF) {
				break
			}
			return nil, inputErr("objects: %w", err)
		}
		if obj == nil {
			continue
		}
		u := &unstructured.Unstructured{Object: obj}
		if u.GetAPIVersion() == ref.APIVersion && u.GetKind() == ref.Kind && matched[u.GetNamespace()] {
			items = append(items, u)
		}
	}
	slices.SortFunc(items, func(a, b *unstructured.Unstructured) int {
		if c := strings.Compare(a.GetNamespace(), b.GetNamespace()); c != 0 {
			return c
		}
		return strings.Compare(a.GetName(), b.GetName())
	})
	out := []any{}
	for _, u := range items {
		raw, err := json.Marshal(u.Object)
		if err != nil {
			return nil, inputErr("objects: %w", err)
		}
		var v any
		if err := decode(raw, &v); err != nil {
			return nil, inputErr("objects: %w", err)
		}
		out = append(out, v)
	}
	return out, nil
}

func checkType(v any, typ string) error {
	switch typ {
	case "array":
		if _, ok := v.([]any); !ok {
			return fmt.Errorf("expected array, got %T", v)
		}
	case "object":
		if _, ok := v.(map[string]any); !ok {
			return fmt.Errorf("expected object, got %T", v)
		}
	default:
		switch v.(type) {
		case []any, map[string]any:
			return fmt.Errorf("expected %s, got %T", typ, v)
		}
		s := fmt.Sprint(v)
		switch typ {
		case "number":
			if _, err := strconv.ParseFloat(s, 64); err != nil {
				return fmt.Errorf("expected number, got %q", s)
			}
		case "bool":
			if _, err := strconv.ParseBool(s); err != nil {
				return fmt.Errorf("expected bool, got %q", s)
			}
		}
	}
	return nil
}

func decode(raw []byte, v *any) error {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	return dec.Decode(v)
}

func readYAML(file string, v any) error {
	raw, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	js, err := yaml.YAMLToJSON(raw)
	if err != nil {
		return err
	}
	return json.Unmarshal(js, v)
}

func fail(err error) {
	fmt.Fprintln(os.Stderr, "render:", err)
	os.Exit(1)
}
