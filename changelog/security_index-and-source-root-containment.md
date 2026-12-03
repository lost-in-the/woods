- Guard untyped `IndexReader` unit and index reads against symlink escapes beyond the published payload directory,
  enforce `Rails.root` containment on legacy initializer/environment and rake file readers, and require `crass >= 1.0.8, < 2`.
