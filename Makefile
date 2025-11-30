all:
	odin build . -out:linear_blind_deconvolution.exe -debug

opti:
	odin build . -out:linear_blind_deconvolution.exe -o:speed -no-bounds-check

clean:
	rm -f ./linear_blind_deconvolution.exe

run:
	./linear_blind_deconvolution.exe
