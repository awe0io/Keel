import Foundation
import Testing

@testable import KeelAdmin

/// The schema v1.2.4 serves, in English as it comes and in Chinese.
private let english: AdminSchema = {
    (try? AdminSchema.decode(Fixture.data("admin_schema.json"))) ?? AdminSchema()
}()
private let chinese = english.inChinese()

@Suite("Admin in Chinese")
struct AdminTextTests {
    @Test func looksUpByTheEnglish() {
        #expect(AdminText.table.count > 4000)
        #expect(AdminText.zh("Domains") == "域名")
        #expect(AdminText.zh("Something new") == "Something new")
        // The "Account" tree is the signed-in user's own; a field named
        // Account is any account.
        #expect(AdminText.navigation("Account") == "我的账号")
        #expect(AdminText.zh("Account") == "账号")
        #expect(AdminText.navigation("Domains") == "域名")
    }

    /// Every label the screens can show has an entry, so a new string
    /// from a schema update shows up here rather than in English on the
    /// phone. Entries the same in both languages (model names, examples)
    /// are in the table too. Subtitles and descriptions aren't shown.
    @Test func coversEveryLabel() {
        var labels = Set<String>()
        for form in english.forms.values {
            labels.formUnion([form.title].compactMap { $0 })
            for section in form.sections {
                labels.formUnion([section.title].compactMap { $0 })
                for field in section.fields {
                    labels.insert(field.label)
                    labels.formUnion([field.placeholder, field.keyLabel, field.valueLabel].compactMap { $0 })
                }
            }
        }
        for list in english.lists.values {
            labels.formUnion([list.title, list.subtitle, list.singularName, list.pluralName].compactMap { $0 })
            labels.formUnion(list.columns.map(\.label) + list.filters.map(\.label))
            labels.formUnion((list.itemActions + list.massActions).map(\.label))
        }
        for (name, cases) in english.enums where name != "TimeZone" && name != "Locale" {
            labels.formUnion(cases.map(\.label))
        }
        for object in english.schemas.values { labels.formUnion(object.variants.map(\.label)) }
        func walk(_ items: [LayoutItem]) {
            for item in items {
                labels.insert(item.name)
                if case .container(_, _, let children) = item { walk(children) }
            }
        }
        for layout in english.layouts {
            labels.insert(layout.name)
            walk(layout.items)
        }
        labels.remove("")
        let missing = labels.filter { AdminText.table[$0] == nil }.sorted()
        #expect(missing.isEmpty, "\(missing.count) without Chinese: \(missing.prefix(20))")
    }

    @Test func translatesTheSchema() {
        let field = chinese.forms["x:Domain"]?.sections.first?.fields.first
        #expect(field?.name == "name")
        #expect(field?.label == "域名")
        #expect(chinese.forms["x:Domain"]?.sections.first?.title == "域名")

        let list = chinese.lists["x:Domain"]
        #expect(list?.title == "域名")
        #expect(list?.columns.map(\.label).contains("已启用") == true)
        #expect(list?.itemActions.first?.label == "查看区域文件")
        #expect(list?.filters.map(\.label).contains("租户") == true)

        #expect(chinese.enumLabel("Weekday", value: "monday") == "星期一")
        #expect(chinese.variantLabel(of: "x:BlobStore", type: "Sharded") == "分片 Blob 存储")
        #expect(chinese.variantLabel(of: "x:BlobStore", type: "PostgreSql") == "PostgreSQL")
    }

    @Test func keepsWhatIsntText() {
        // Names, types and values stay as the server has them.
        #expect(chinese.forms["x:Domain"]?.sections.first?.fields.map(\.name)
            == english.forms["x:Domain"]?.sections.first?.fields.map(\.name))
        #expect(chinese.enumCases("Weekday").map(\.name) == english.enumCases("Weekday").map(\.name))
        #expect(chinese.variants(of: "x:BlobStore").map(\.name) == english.variants(of: "x:BlobStore").map(\.name))
        #expect(chinese.lists["x:Domain"]?.columns.map(\.name) == english.lists["x:Domain"]?.columns.map(\.name))
        #expect(chinese.fields.count == english.fields.count)
        // Navigation is looked up on screen, where "Account" differs.
        #expect(chinese.layouts.map(\.name) == english.layouts.map(\.name))
        // Examples that are addresses stay as they are.
        let url = chinese.forms["x:AiModelAnthropic"]?.sections.flatMap(\.fields).first { $0.name == "url" }
        #expect(url?.placeholder == "https://api.anthropic.com")
        // Time zones keep their IANA names.
        #expect(chinese.enumCases("TimeZone") == english.enumCases("TimeZone"))
    }

    @Test func namesLocalesTheWayTheSystemDoes() {
        let label = chinese.enumLabel("Locale", value: "zh-CN")
        #expect(label.contains("中文"), "\(label)")
    }
}
