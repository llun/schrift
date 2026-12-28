import SwiftUI
import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class HomeRouteTests: XCTestCase {
    /// One path serves the split view and the compact stack: the page a stack ends on is the page
    /// a wide window shows, whether it was opened from the list, Search or another page.
    func testTheTopPageOfTheStackIsTheOpenPage() throws {
        let first = DocumentEditorRoute(document: try document("1"))
        let second = DocumentEditorRoute(createdDocument: try document("2"))
        XCTAssertNil(([] as [HomeRoute]).openPage)
        XCTAssertNil(([.search] as [HomeRoute]).openPage)
        XCTAssertEqual(([.search, .document(first)] as [HomeRoute]).openPage, first)
        XCTAssertEqual(([.document(first), .document(second)] as [HomeRoute]).openPage, second)
        XCTAssertEqual(
            ([.document(second)] as [HomeRoute]).openPage?.entryIntent, second.entryIntent,
            "a page just created keeps its place in typing")
        var path: [HomeRoute] = [.search, .document(first)]
        path.openPage = second
        XCTAssertEqual(path, [.document(second)])
        path.openPage = nil
        XCTAssertEqual(path, [])
    }

    func testIncreaseContrastDrawsTheFaintRolesInATextInk() {
        for theme in AppTheme.allCases {
            for style in [UIUserInterfaceStyle.light, .dark] {
                let palette = DocsPalette(theme: theme, isDark: style == .dark)
                let expected = hexColorComponents(palette.textTertiary)
                let traits = UITraitCollection(traitsFrom: [
                    UITraitCollection(userInterfaceStyle: style), UITraitCollection(accessibilityContrast: .high),
                ])
                var red: CGFloat = 0
                var green: CGFloat = 0
                var blue: CGFloat = 0
                UIColor(theme.colors.borderDefault).resolvedColor(with: traits)
                    .getRed(&red, green: &green, blue: &blue, alpha: nil)
                XCTAssertEqual(red, expected.red, accuracy: 0.01)
                XCTAssertEqual(green, expected.green, accuracy: 0.01)
                XCTAssertEqual(blue, expected.blue, accuracy: 0.01)
            }
        }
    }

    private func document(_ digit: Character) throws -> SchriftCore.Document {
        let id = String(repeating: String(digit), count: 8) + "-1111-4111-8111-111111111111"
        return try XCTUnwrap(
            JSONDecoder.docsAPI.decode(
                PaginatedResponse<SchriftCore.Document>.self,
                from: HomeViewModelTestCase.paginatedFixture(id: id, title: "Page", isFavorite: false)
            ).results.first)
    }

    func testASearchResultAsksOnceForItsMatchAndAPlainRowNever() throws {
        let page = try document("1")
        XCTAssertNil(DocumentEditorRoute(document: page, searchQuery: "  ").findIntent)
        let route = DocumentEditorRoute(document: page, searchQuery: "palette")
        XCTAssertEqual(route.findIntent?.consume(), "palette")
        XCTAssertNil(route.findIntent?.consume(), "coming back to the page does not search it again")
        XCTAssertNotEqual(route, DocumentEditorRoute(document: page, searchQuery: "palette"))
    }
}
