package bundle

import (
	"bytes"
	_ "embed"
	"encoding/xml"
	"text/template"

	"appifier/internal/config"
	"appifier/internal/manifest"
)

//go:embed Info.plist.tmpl
var infoTemplate string

var infoPlistTemplate = template.Must(template.New("Info.plist").Funcs(template.FuncMap{
	"xml": func(text string) (string, error) {
		var escaped bytes.Buffer
		err := xml.EscapeText(&escaped, []byte(text))
		return escaped.String(), err
	},
}).Parse(infoTemplate))

func infoPlist(cfg *config.Config, m *manifest.Manifest) ([]byte, error) {
	var output bytes.Buffer
	err := infoPlistTemplate.Execute(&output, map[string]any{"App": m.App, "Version": cfg.Version})
	return output.Bytes(), err
}
