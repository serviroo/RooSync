package main

import (
	"errors"

	"github.com/ncruces/zenity"
)

func listDialogSingle(text string, rows []string, title string) (string, error) {
	selection, err := zenity.List(
		text,
		rows,
		zenity.Title(title),
		zenity.Width(680),
		zenity.Height(420),
		zenity.OKLabel("Continue"),
		zenity.CancelLabel("Back"),
	)
	if err != nil {
		return "", err
	}
	return selection, nil
}

func listDialog(text string, rows []string, title string) (string, error) {
	return listDialogSingle(text, rows, title)
}

func entryDialog(text, title, prefill string) (string, error) {
	return zenity.Entry(
		text,
		zenity.Title(title),
		zenity.EntryText(prefill),
		zenity.Width(560),
	)
}

func cancelled(err error) bool {
	return errors.Is(err, zenity.ErrCanceled)
}
