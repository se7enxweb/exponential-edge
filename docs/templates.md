# Templates

Templates are [Leaf 4](https://docs.vapor.codes/leaf/overview/) files in the site's `templates` directory. A name the
site does not have comes from the built-in templates, so a new site works with none of its own.

| Template | Used for |
|---|---|
| `base.leaf` | the page frame: `#import("title")` and `#import("body")` |
| `content/<class identifier>.leaf` | content of that class (`content/article.leaf`) |
| `content/default.leaf` | content of every other class |
| `content/folder.leaf` | the built-in folder page (a heading, rich text fields and the children) |
| `partials/children.leaf` | the list of children |
| `error.leaf` | 404, 503 and other errors |

A route's `template` key names a template for its pages instead.

## The context

```text
site.id, site.name, site.tagline, site.logoURL, site.primaryColor, site.footer, site.extra.<key>
site.lang (ger-DE), site.htmlLang (de-DE), site.home (/ or /de/)
site.languages[]: prefix, lang, label, current, href

page.path, page.mode (ssr, static, error), page.preview, page.generatedAt, page.edgeVersion

content.id, content.locationId, content.parentLocationId, content.name, content.classIdentifier, content.className,
content.language, content.url (the Edge address), content.published, content.modified
content.fields[]: kind, identifier, text, html, image, value
content.field.<identifier>: the same, by identifier
content.preview: the fragment's fields of a draft

children[]: content items as above;  childrenTotal

error.status, error.title, error.detail
```

`field.kind` is `text`, `html` (rich text: `html`, and `text` when the API sends it), `image` (`image.src`,
`image.srcset`, `image.alt`, `image.width`, `image.height`), `number`, `bool`, `list` (`text` joins the names),
`json` (anything else, in `value`) or `empty`.

## Example: an article

```leaf
#extend("base"):
#export("title"):#(content.name)#endexport
#export("body"):
<article>
  <h1>#(content.field.title.text)</h1>
  #if(content.field.image.image):
  <img src="#(content.field.image.image.src)" srcset="#(content.field.image.image.srcset)" sizes="100vw" alt="#(content.field.image.image.alt)">
  #endif
  #unsafeHTML(content.field.body.html)
  <p><time>#(content.published)</time></p>
</article>
#endexport
#endextend
```

`#(...)` escapes HTML. `#unsafeHTML(...)` does not: use it only for rich text the CMS rendered.
