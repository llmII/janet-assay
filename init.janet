###
### Compatibility shim for old testing framework
###
### This re-exports the old framework from .old/testing while we develop
### the new janet-assay framework.
###
### Eventually this will be replaced with the new framework.
###

(import ../.old/testing :prefix "" :export true)
