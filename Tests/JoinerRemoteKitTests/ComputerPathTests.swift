import Testing
@testable import JoinerRemoteKit

@Suite struct ComputerPathTests {
    @Test func tellsWindowsPathsApart() {
        #expect(ComputerPath.isWindows(#"C:\Users\sam\Websites\App"#))
        #expect(ComputerPath.isWindows("D:/src/app"))
        #expect(ComputerPath.isWindows("C:"))
        #expect(ComputerPath.isWindows(#"\\studio\builds\app"#))
        #expect(ComputerPath.isWindows(#"Websites\App"#))
        #expect(!ComputerPath.isWindows("/Users/sam/src/app"))
        #expect(!ComputerPath.isWindows("~/src/app"))
        #expect(!ComputerPath.isWindows("src/app"))
        #expect(ComputerPath.isWindows("src/app", os: "windows"))
        #expect(!ComputerPath.isWindows(#"C:\x"#, os: "mac"))
    }

    @Test func namesTheLastPart() {
        #expect(ComputerPath.lastComponent(#"C:\Users\sam\Websites\App"#) == "App")
        #expect(ComputerPath.lastComponent(#"C:\Users\sam\Websites\App\"#) == "App")
        #expect(ComputerPath.lastComponent(#"C:\Users\sam/Websites/My App"#) == "My App")
        #expect(ComputerPath.lastComponent(#"C:\"#) == "C:")
        #expect(ComputerPath.lastComponent(#"\\studio\builds"#) == "builds")
        #expect(ComputerPath.lastComponent("/Users/sam/src/app/") == "app")
        #expect(ComputerPath.lastComponent("/") == "/")
        #expect(ComputerPath.lastComponent("") == "")
        // A backslash in a POSIX name is part of the name.
        #expect(ComputerPath.lastComponent(#"/tmp/a\b"#) == #"a\b"#)
    }

    @Test func extensions() {
        #expect(ComputerPath.pathExtension(#"C:\Users\sam\Pictures\Shot 1.PNG"#) == "PNG")
        #expect(ComputerPath.pathExtension(#"C:\src\app\.gitignore"#) == "")
        #expect(ComputerPath.pathExtension(#"C:\src\app.v2\Makefile"#) == "")
        #expect(ComputerPath.pathExtension("/src/app/main.swift") == "swift")
    }

    @Test func appendsWithTheFoldersSeparator() {
        #expect(ComputerPath.appending("New", to: #"C:\Users\sam\Websites"#) == #"C:\Users\sam\Websites\New"#)
        #expect(ComputerPath.appending("New", to: #"C:\Users\sam\Websites\"#) == #"C:\Users\sam\Websites\New"#)
        #expect(ComputerPath.appending("New", to: #"C:\"#) == #"C:\New"#)
        #expect(ComputerPath.appending("New", to: "/Users/sam/src/") == "/Users/sam/src/New")
        #expect(ComputerPath.appending("New", to: "/") == "/New")
        #expect(ComputerPath.appending("New", to: "D:/src", os: "windows") == #"D:/src\New"#)
    }

    @Test func shortensKeepingTheLastParts() {
        #expect(ComputerPath.tail(#"C:\Users\sam\Websites\App"#, count: 2) == #"Websites\App"#)
        #expect(ComputerPath.tail("/Users/sam/src/app", count: 2) == "src/app")
        #expect(ComputerPath.abbreviate(#"C:\Users\sam\Websites\App\src\main.rs"#) == #"...\App\src\main.rs"#)
        #expect(ComputerPath.abbreviate("/Users/sam/src/app/Sources/main.swift") == ".../app/Sources/main.swift")
        #expect(ComputerPath.abbreviate(#"C:\App\main.rs"#) == #"C:\App\main.rs"#)
    }

    @Test func comparesFolders() {
        #expect(ComputerPath.same(#"C:\Users\sam\Websites\App"#, #"c:/users/sam/websites/app/"#))
        #expect(!ComputerPath.same(#"C:\Users\sam\Websites\App"#, #"D:\Users\sam\Websites\App"#))
        #expect(ComputerPath.same("/Users/sam/src/app/", "/Users/sam/src/app"))
        #expect(!ComputerPath.same("/Users/sam/src/App", "/Users/sam/src/app"))
        #expect(!ComputerPath.same("/src/app", "src/app"))
    }
}
