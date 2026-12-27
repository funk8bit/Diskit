#pragma once
#include <gtk/gtk.h>
#include <functional>

// Holds one child and states at least what `need` gives for an orientation as
// its minimum: a scrolled list states one row, a scrolling path its current
// crumb, where the scrolled window itself states no minimum. The need is read
// whenever GTK measures, so it follows the content and the font. It expands
// where its child does.
GtkWidget *diskit_need_bin_new(GtkWidget *child, std::function<int(GtkOrientation)> need);

// One row of `list`: the first shown child's minimum height (a list box's
// row, a flow box's child, a list view's row); a column view adds its header
// to its list's first row. No shown row needs no height.
int diskit_first_row_height(GtkWidget *list);
