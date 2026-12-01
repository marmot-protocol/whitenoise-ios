import CoreGraphics
import Testing
@testable import whitenoise_ios

struct DeviceLinkCodeGridLayoutTests {
    private typealias Grid = DeviceLinkCodeGridLayout

    private func rowWidth(cells: Int, cellWidth: CGFloat) -> CGFloat {
        cellWidth * CGFloat(cells) + Grid.columnSpacing * CGFloat(cells - 1)
    }

    @Test func sevenEmojiAreAlwaysFourOverThree() {
        #expect(Grid.rowCounts(7) == [4, 3])
    }

    @Test func noRowHoldsMoreThanFour() {
        for count in 0...12 {
            let rows = Grid.rowCounts(count)
            #expect(rows.reduce(0, +) == count)
            #expect(rows.allSatisfy { $0 <= 4 })
            #expect(rows.dropLast().allSatisfy { $0 == 4 })
        }
    }

    @Test func fourCellsFitAcrossAnyWidthInsteadOfReflowing() {
        // From an iPhone SE row inside a list to an iPad, and from the default
        // text size to the largest accessibility size.
        for available in [200, 248, 288, 343, 402, 768] as [CGFloat] {
            for ideal in [68, 90, 160] as [CGFloat] {
                let cell = Grid.cellWidth(ideal: ideal, available: available)
                #expect(cell > 0)
                #expect(cell <= ideal)
                #expect(rowWidth(cells: 4, cellWidth: cell) <= available + 0.001)
            }
        }
    }

    @Test func cellsKeepTheirIdealWidthWhenFourFit() {
        let roomy = rowWidth(cells: 4, cellWidth: 68) + 1
        #expect(Grid.cellWidth(ideal: 68, available: roomy) == 68)
        #expect(Grid.cellWidth(ideal: 68, available: nil) == 68)
        #expect(Grid.cellWidth(ideal: 68, available: .infinity) == 68)
    }

    @Test func noSpaceGivesEmptyCellsNotNegativeOnes() {
        #expect(Grid.cellWidth(ideal: 68, available: 0) == 0)
    }
}
