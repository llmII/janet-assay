(declare-project
  :name "janet-assay"
  :description "A comprehensive testing framework for Janet"
  :author "llmII <dev@amlegion.org>"
  :license "ISC"
  :url "https://github.com/llmII/janet-assay"
  :version "0.1.0")

(declare-source
  :source ["assay"])

# Windows needs to link against psapi.lib for GetProcessMemoryInfo
(def- is-windows (= (os/which) :windows))

(declare-native
  :name "assay/memory"
  :source ["src/memory.c"]
  :lflags (if is-windows ["psapi.lib"] []))

# Format C code with astyle
(phony "format-c" []
       (print "Formatting C source files with astyle...")
       (os/shell "astyle --options=.astylerc src/*.c"))

# Format Janet code with janet-format
(phony "format-janet" []
       (print "Formatting Janet source files with janet-format...")
       (os/shell (string "find . -name '*.janet' "
                         "-not -path './jpm_tree/*' "
                         "-not -path './build/*' "
                         "| xargs janet-format -f")))

# Format all code
(phony "format" ["format-c" "format-janet"]
       (print "All code formatted"))

# Generate markdown from org files
(phony "gen-docs" []
       (print "Generating markdown documentation from org files...")
       (os/shell (string "emacs --batch --eval \"(require 'ox-md)\" "
                         "README.org -f org-md-export-to-markdown")))

# Clean generated files
(phony "clean-gen" []
       (print "Cleaning generated files...")
       (os/shell "rm -f README.md"))

# Clean build artifacts
(phony "clean" ["clean-gen"]
       (print "Cleaning build artifacts...")
       (os/shell "rm -rf build jpm_tree"))

# Release task - format code and generate docs
(phony "release" ["clean" "format" "gen-docs"]
       (print "Release preparation complete"))
