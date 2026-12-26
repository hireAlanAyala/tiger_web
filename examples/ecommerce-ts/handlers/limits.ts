// What the shop takes of what a person types, at most. Each is checked where
// the request is read (`route`), so that nothing written from then on is
// more. The schema does not state them: a product made before them may
// break one, and stays as it is until it is edited.

// The name of a product or a collection, in characters. The home page
// shows fifty of each, and a page holds 130,560 bytes: a hundred names
// of a hundred characters are 30,000 bytes at most (a character is at
// most three), and leave room for all the rest of the page.
export const name_length_max = 100;

// A price: a million dollars. Far above what the shop sells, and low
// enough to catch a price typed with digits too many.
export const price_cents_max = 100_000_000;

// What a product's stock may be set to. Stock moves by adding to it (a
// transfer, a cancelled order given back), and must stay a number
// JavaScript holds exactly, below 2^53: that is nine million times this.
export const inventory_max = 1_000_000_000;

// An email address, in characters: the longest that mail can be sent to
// (RFC 5321).
export const email_length_max = 254;

// The address of an image, in bytes of JSON: how a worker is given it
// and gives it back, beside the thumbnail's own (process_image.ts), in
// at most 4,096. Real ones, signed ones too, are under 2,000.
export const image_url_json_max = 3_000;

// What no text of a page may hold: the control characters, other than
// tab and line breaks. Text pasted from a document can carry one, and a
// render that writes one fails: a name with one would take the home page
// down for everyone.
export const control_characters = /[\x00-\x08\x0b\x0c\x0e-\x1f]/;
