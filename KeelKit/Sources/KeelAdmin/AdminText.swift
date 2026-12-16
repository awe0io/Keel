import Foundation

/// Chinese for the server's schema, which only has English: navigation,
/// form and list titles, field labels, placeholders, enum and variant
/// names, and the dashboards' names, titles and descriptions. Looked up by
/// the English text (`Resources/admin-zh.json`); anything missing shows in
/// English. Field descriptions aren't shown, so they aren't translated.
/// See docs/ADMIN.md.
public enum AdminText {
    /// Whether the app shows in Chinese. On an English phone the schema's
    /// own English is the translation, so nothing is looked up. The app
    /// sets it at launch from the language it runs in.
    nonisolated(unsafe) public static var chinese = true

    public static func zh(_ english: String) -> String {
        chinese ? table[english] ?? english : english
    }

    /// The names in the navigation. The same table, except that the
    /// "Account" tree is the signed-in user's own.
    public static func navigation(_ english: String) -> String {
        english == "Account" ? String(localized: "我的账号") : zh(english)
    }

    /// Locales by their identifier, as the system names them in Chinese
    /// ("zh-CN" is 中文（中国）, or Chinese (China) in English); the schema's English where it can't.
    public static func locale(_ identifier: String, english: String) -> String {
        (chinese ? zhHans : Locale.current).localizedString(forIdentifier: identifier) ?? english
    }

    static let table: [String: String] = {
        guard let url = Bundle.module.url(forResource: "admin-zh", withExtension: "json"),
            let data = try? Data(contentsOf: url),
            let table = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return table
    }()

    private static let zhHans = Locale(identifier: "zh-Hans")
}

extension AdminSchema {
    /// The schema with its labels in Chinese. The navigation keeps its
    /// English names, which the screens look up with `AdminText.navigation`;
    /// time zones keep their IANA names.
    public func inChinese() -> AdminSchema {
        var schema = self
        let zh = AdminText.zh
        for (name, form) in forms {
            var form = form
            form.title = form.title.map(zh)
            form.subtitle = form.subtitle.map(zh)
            for s in form.sections.indices {
                form.sections[s].title = form.sections[s].title.map(zh)
                for f in form.sections[s].fields.indices {
                    var field = form.sections[s].fields[f]
                    field.label = zh(field.label)
                    field.placeholder = field.placeholder.map(zh)
                    field.keyLabel = field.keyLabel.map(zh)
                    field.valueLabel = field.valueLabel.map(zh)
                    form.sections[s].fields[f] = field
                }
            }
            schema.forms[name] = form
        }
        for (name, list) in lists {
            var list = list
            list.title = zh(list.title)
            list.subtitle = list.subtitle.map(zh)
            list.singularName = list.singularName.map(zh)
            list.pluralName = list.pluralName.map(zh)
            for c in list.columns.indices { list.columns[c].label = zh(list.columns[c].label) }
            for f in list.filters.indices { list.filters[f].label = zh(list.filters[f].label) }
            for a in list.itemActions.indices { list.itemActions[a].label = zh(list.itemActions[a].label) }
            for a in list.massActions.indices { list.massActions[a].label = zh(list.massActions[a].label) }
            schema.lists[name] = list
        }
        for (name, cases) in enums where name != "TimeZone" {
            schema.enums[name] = cases.map { item in
                var item = item
                item.label = name == "Locale" ? AdminText.locale(item.name, english: item.label) : zh(item.label)
                // Shown for trace events.
                item.explanation = item.explanation.map(zh)
                return item
            }
        }
        for (name, object) in schemas {
            guard case .multiple(let variants) = object else { continue }
            schema.schemas[name] = .multiple(
                variants: variants.map { variant in
                    var variant = variant
                    variant.label = zh(variant.label)
                    return variant
                })
        }
        schema.dashboards = dashboards.map { dashboard in
            var dashboard = dashboard
            dashboard.label = zh(dashboard.label)
            for i in dashboard.items.indices {
                dashboard.items[i].title = zh(dashboard.items[i].title)
                dashboard.items[i].description = dashboard.items[i].description.map(zh)
                for s in dashboard.items[i].series.indices {
                    dashboard.items[i].series[s].label = zh(dashboard.items[i].series[s].label)
                }
            }
            return dashboard
        }
        return schema
    }
}
